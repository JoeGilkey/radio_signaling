// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:typed_data';

import '../../dsp/crc16_mdc.dart';
import '../../dsp/mdc1200_interleaver.dart';
import '../../dsp/sync_detector.dart';
import 'mdc1200_event.dart';

/// Per-stream framing pipeline for MDC-1200: differential decode →
/// sync detection → 112-bit codeword collection → de-interleave →
/// CRC check → emission.
///
/// One instance handles one bit stream. The Goertzel-based decoder
/// uses a single instance; the multi-phase demodulator uses five
/// (one per phase offset), since the bits from different phase
/// offsets are statistically independent and must not be mixed in
/// the same shift register.
///
/// This class doesn't know about audio — it consumes raw demodulated
/// bits and emits decoded events. See [Mdc1200Decoder] for the
/// audio-side wiring.
final class Mdc1200FramingPipeline {
  /// Creates a framing pipeline.
  ///
  /// [syncTolerance] is the bit-error budget for sync-word matching.
  /// [onEvent] is invoked when a complete frame (single or double
  /// codeword) has been collected and CRC-verified or speculatively
  /// emitted.
  Mdc1200FramingPipeline({
    required int syncTolerance,
    required this.onEvent,
  }) : _syncDetector = SyncWordDetector(
          pattern: _syncPattern,
          patternBits: _syncPatternBits,
          tolerance: syncTolerance,
        );

  /// MDC-1200 sync word: 40 bits, 0x07092a446f.
  static const int _syncPattern = 0x07092a446f;

  /// Bits in the sync word.
  static const int _syncPatternBits = 40;

  /// Bits in one MDC-1200 codeword.
  static const int _codewordBits = Mdc1200Interleaver.codewordBits;

  /// Opcodes that indicate a double-packet frame.
  static const Set<int> _doublePacketOpcodes = <int>{
    0x35, // DOUBLE_PACKET_TYPE1
    0x55, // DOUBLE_PACKET_TYPE2
    0x80, // SELECTIVE_CALL_1
    0x82, // SELECTIVE_CALL_2
  };

  /// Callback invoked when a frame completes. The pipeline doesn't
  /// construct [Mdc1200Event] directly because it doesn't have access
  /// to stream-time information — that's the caller's responsibility.
  final void Function(Mdc1200FrameDecode decode) onEvent;

  final SyncWordDetector _syncDetector;

  // Previous raw symbol for differential decoding.
  int _prevRawBit = 0;
  bool _haveDifferentialReference = false;

  // Framing state.
  _State _state = _State.searchingSync;
  final List<int> _bits = <int>[];
  final List<double> _qualities = <double>[];

  // Held primary, awaiting secondary codeword.
  Uint8List? _heldPrimaryBytes;
  int _heldPrimaryOp = 0;
  int _heldPrimaryArg = 0;
  String _heldPrimaryUnitId = '';
  double _heldPrimaryAvgQuality = 0.0;

  /// Feed one raw (modulated) symbol bit and its per-symbol confidence
  /// (0..1). The pipeline does differential decoding internally.
  void feedRawBit(int rawBit, double quality) {
    if (!_haveDifferentialReference) {
      _prevRawBit = rawBit;
      _haveDifferentialReference = true;
      return;
    }
    final dataBit = rawBit ^ _prevRawBit;
    _prevRawBit = rawBit;

    switch (_state) {
      case _State.searchingSync:
        final match = _syncDetector.feed(dataBit);
        if (match != null) {
          _state = _State.collectingPrimary;
          _bits.clear();
          _qualities.clear();
        }
      case _State.collectingPrimary:
        _bits.add(dataBit);
        _qualities.add(quality);
        if (_bits.length >= _codewordBits) {
          _handlePrimaryComplete();
        }
      case _State.collectingSecondary:
        _bits.add(dataBit);
        _qualities.add(quality);
        if (_bits.length >= _codewordBits) {
          _handleSecondaryComplete();
        }
    }
  }

  void _handlePrimaryComplete() {
    final bytes = Mdc1200Interleaver.deinterleave(_bits);
    final primary = bytes.sublist(0, 4);
    final frame = bytes.sublist(0, 6);
    final crcOk = Mdc1200Crc.verify(frame);
    final avgQuality = _averageQuality();

    final op = primary[0];
    final arg = primary[1];
    final unitId = ((primary[2] << 8) | primary[3])
        .toRadixString(16)
        .padLeft(4, '0')
        .toUpperCase();

    if (crcOk && _doublePacketOpcodes.contains(op)) {
      // Hold and collect secondary.
      _heldPrimaryBytes = Uint8List.fromList(primary);
      _heldPrimaryOp = op;
      _heldPrimaryArg = arg;
      _heldPrimaryUnitId = unitId;
      _heldPrimaryAvgQuality = avgQuality;
      _state = _State.collectingSecondary;
      _bits.clear();
      _qualities.clear();
      return;
    }

    if (crcOk) {
      onEvent(Mdc1200FrameDecode(
        op: op,
        arg: arg,
        unitId: unitId,
        primary: Uint8List.fromList(primary),
        secondary: null,
        crcOk: true,
        avgQuality: avgQuality,
      ),);
    }
    // Note: we don't speculatively emit on CRC failure in this design
    // — the multi-phase demod produces lots of garbage on the wrong
    // phases, and emitting bad frames per-stream would flood the bus.
    // Speculative emission can be added later as an option on the
    // decoder.
    _resetForNextBurst();
  }

  void _handleSecondaryComplete() {
    final bytes = Mdc1200Interleaver.deinterleave(_bits);
    final secondary = bytes.sublist(0, 4);
    final frame = bytes.sublist(0, 6);
    final crcOk = Mdc1200Crc.verify(frame);
    final avgQuality = _averageQuality();

    final combinedQuality =
        ((_heldPrimaryAvgQuality + avgQuality) / 2.0).clamp(0.0, 1.0);

    onEvent(Mdc1200FrameDecode(
      op: _heldPrimaryOp,
      arg: _heldPrimaryArg,
      unitId: _heldPrimaryUnitId,
      primary: _heldPrimaryBytes!,
      secondary: Uint8List.fromList(secondary),
      crcOk: crcOk,
      avgQuality: combinedQuality,
    ),);
    _resetForNextBurst();
  }

  double _averageQuality() {
    if (_qualities.isEmpty) return 0.0;
    var sum = 0.0;
    for (final q in _qualities) {
      sum += q;
    }
    return sum / _qualities.length;
  }

  void _resetForNextBurst() {
    _state = _State.searchingSync;
    _bits.clear();
    _qualities.clear();
    _syncDetector.reset();
    _heldPrimaryBytes = null;
  }

  /// Clear all state. Called by the decoder's [reset].
  void reset() {
    _resetForNextBurst();
    _haveDifferentialReference = false;
    _prevRawBit = 0;
  }
}

enum _State { searchingSync, collectingPrimary, collectingSecondary }

/// Internal record passed from the framing pipeline to the decoder
/// when a frame completes. The decoder turns it into an
/// [Mdc1200Event] with stream-time information.
///
/// Not part of the package's public API — exposed only across files
/// within `lib/src/`.
final class Mdc1200FrameDecode {
  /// Constructs a frame-decode record.
  Mdc1200FrameDecode({
    required this.op,
    required this.arg,
    required this.unitId,
    required this.primary,
    required this.secondary,
    required this.crcOk,
    required this.avgQuality,
  });

  /// First byte of the primary packet (opcode).
  final int op;

  /// Second byte of the primary packet (argument).
  final int arg;

  /// Unit ID as a 4-digit uppercase hex string.
  final String unitId;

  /// Primary packet bytes [op, arg, unitIdHigh, unitIdLow].
  final Uint8List primary;

  /// Secondary packet bytes for double-codeword frames, or null.
  final Uint8List? secondary;

  /// Whether the CRC verified for this frame's payload.
  final bool crcOk;

  /// Average per-symbol confidence across the decoded payload bits.
  final double avgQuality;
}
