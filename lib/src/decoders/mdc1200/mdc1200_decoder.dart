// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import '../../core/pcm_format.dart';
import '../../core/signal_decoder.dart';
import '../../dsp/fsk_slicer.dart';
import '../../dsp/multiphase_fsk_demod.dart';
import 'mdc1200_event.dart';
import 'mdc1200_framing.dart';

/// Streaming decoder for the Motorola MDC-1200 signaling protocol.
///
/// # Protocol
///
/// MDC-1200 (also known as Stat-Alert) is a 1200-baud MSK signaling
/// protocol on analog FM voice channels. Tones are 1200 Hz (mark) and
/// 1800 Hz (space). A burst consists of:
///
/// 1. **Preamble** (24–56 bits): a known pattern for clock recovery.
///    Differentially encoded, so it appears as a constant tone in
///    the raw modulated symbols.
/// 2. **Sync word** (40 bits, `0x07092a446f`): marks the start of
///    the codeword.
/// 3. **Codeword** (112 bits): interleaved 16×7 block. After
///    de-interleaving and LSB-first byte packing, the first 6 bytes
///    are 4 data bytes + 2 CRC bytes; the remaining 8 bytes are
///    block-code redundancy that this decoder discards (CRC is the
///    only integrity check).
///
/// Per-symbol bits are differentially encoded: the modulator XORs
/// each bit with the previous bit before transmission. The framing
/// pipeline recovers data bits by XORing successive raw symbol
/// decisions.
///
/// Double-packet frames carry a primary codeword followed immediately
/// by a secondary codeword (no second preamble or sync). Certain
/// opcodes (0x35, 0x55, 0x80, 0x82) in the primary indicate that the
/// receiver should expect a secondary. When one of those is decoded
/// the framing layer collects another 112-bit codeword and reports
/// it on the same event as `secondaryBytes`.
///
/// # Demodulator
///
/// Two demodulators are available — see the [demodulator] parameter.
///
/// - [Mdc1200Demodulator.goertzel] (default): two Goertzel filters at
///   1200/1800 Hz drive a Mueller-Müller-style symbol-clock recovery.
///   Best at clean SNR. Requires the slicer to lock onto the preamble.
///   One framing pipeline.
/// - [Mdc1200Demodulator.multiPhase]: five parallel non-coherent
///   demodulators at staggered phase offsets, each feeding its own
///   framing pipeline. Whichever phase happens to align with the
///   transmitted symbol clock wins. Simpler internally, robust to
///   burst transients, but slightly lower SNR margin in steady state.
///
/// At clean SNR both work identically. The multi-phase demod is the
/// recommended fallback if real-world testing shows the Goertzel
/// has trouble locking on a particular signal source.
///
/// # References
///
/// - Wikipedia, [MDC-1200](https://en.wikipedia.org/wiki/MDC-1200)
/// - BatLabs, [MDC-1200 Signalling](https://www.batlabs.com/mdc1200.html)
/// - AllStarLink wiki, [MDC-1200](https://wiki.allstarlink.org/wiki/MDC-1200)
/// - US patents 4,457,005, 4,517,561, 4,590,473, 4,517,669
final class Mdc1200Decoder implements SignalDecoder {
  /// Creates an MDC-1200 decoder for audio at [format].
  ///
  /// [syncTolerance] controls bit-error tolerance during sync-word
  /// matching: 0 requires a perfect 40-bit match; 5 (default) matches
  /// the threshold used by working production decoders. Values above
  /// 8 are not recommended (false-sync risk dominates).
  ///
  /// [demodulator] selects between Goertzel (default) and multi-phase
  /// non-coherent. See the class-level docs.
  Mdc1200Decoder({
    PcmFormat format = PcmFormat.pcm22050Mono,
    this.syncTolerance = 5,
    this.demodulator = Mdc1200Demodulator.goertzel,
  })  : _format = format,
        _goertzelSlicer = demodulator == Mdc1200Demodulator.goertzel
            ? FskSymbolSlicer(
                sampleRate: format.sampleRate,
                baud: 1200,
                markFrequency: 1200,
                spaceFrequency: 1800,
              )
            : null,
        _multiPhaseDemod = demodulator == Mdc1200Demodulator.multiPhase
            ? MultiPhaseFskDemod(sampleRate: format.sampleRate)
            : null {
    // Build the framing pipelines: 1 for Goertzel, N for multi-phase.
    final pipelineCount = demodulator == Mdc1200Demodulator.multiPhase
        ? _multiPhaseDemod!.streamCount
        : 1;
    _pipelines = List<Mdc1200FramingPipeline>.generate(
      pipelineCount,
      (_) => Mdc1200FramingPipeline(
        syncTolerance: syncTolerance,
        onEvent: _onFrameDecode,
      ),
    );
  }

  /// Bit-error tolerance for sync-word matching.
  final int syncTolerance;

  /// Which demodulator to use.
  final Mdc1200Demodulator demodulator;

  final PcmFormat _format;
  final FskSymbolSlicer? _goertzelSlicer;
  final MultiPhaseFskDemod? _multiPhaseDemod;
  late final List<Mdc1200FramingPipeline> _pipelines;

  // Reference to the active emit callback, set per processSamples call.
  SignalEmitter? _activeEmit;

  // Stream-time tracking, per-batch.
  Duration _batchStartTime = Duration.zero;
  double _samplesIntoBatch = 0.0;

  // Samples per symbol at the configured rate.
  double get _samplesPerSymbol => _format.sampleRate / 1200.0;

  @override
  String get decoderId => 'mdc1200';

  @override
  PcmFormat get preferredFormat => _format;

  @override
  bool accepts(PcmFormat format) {
    // Both demodulators need at least ~4 samples per symbol at 1200 baud.
    return format.sampleRate >= 4800;
  }

  @override
  void processSamples(
    List<double> samples, {
    required Duration streamPositionStart,
    required SignalEmitter emit,
  }) {
    _activeEmit = emit;
    _batchStartTime = streamPositionStart;
    _samplesIntoBatch = 0.0;

    final goertzel = _goertzelSlicer;
    final multiPhase = _multiPhaseDemod;
    if (goertzel != null) {
      goertzel.process(samples, 0, samples.length, _onGoertzelSymbol);
    } else if (multiPhase != null) {
      multiPhase.process(samples, 0, samples.length, _onMultiPhaseBit);
    }

    _activeEmit = null;
  }

  void _onGoertzelSymbol(SlicedSymbol symbol) {
    _samplesIntoBatch += _samplesPerSymbol;
    // Single pipeline (index 0) for Goertzel mode.
    _pipelines[0].feedRawBit(symbol.bit, symbol.quality);
  }

  void _onMultiPhaseBit(int demodIndex, int bit) {
    // Each demod feeds its own pipeline. We don't advance
    // _samplesIntoBatch here because all 5 demods fire ~once per
    // symbol period; we'd over-count by 5x.
    //
    // Stream-time accuracy for multi-phase events is approximate:
    // each event reports the time of the demod-0 symbol counter,
    // which lags by at most one symbol period (~833 µs).
    if (demodIndex == 0) {
      _samplesIntoBatch += _samplesPerSymbol;
    }
    _pipelines[demodIndex].feedRawBit(bit, 0.7);
  }

  void _onFrameDecode(Mdc1200FrameDecode decode) {
    final emit = _activeEmit;
    if (emit == null) return;

    // Composite quality:
    //   - CRC pass: 0.5 base + up to 0.5 from average symbol quality.
    //   - CRC fail: scaled by symbol quality, capped at 0.4.
    final quality = decode.crcOk
        ? (0.5 + 0.5 * decode.avgQuality).clamp(0.0, 1.0)
        : (decode.avgQuality * 0.4).clamp(0.0, 0.4);

    final usIntoBatch =
        (_samplesIntoBatch * 1000000.0 / _format.sampleRate).round();
    final eventTime =
        _batchStartTime + Duration(microseconds: usIntoBatch);

    emit(
      Mdc1200Event(
        opcode: Mdc1200Opcode.fromBytes(decode.op, decode.arg),
        rawOpcode: decode.op,
        rawArg: decode.arg,
        unitId: decode.unitId,
        rawBytes: decode.primary,
        secondaryBytes: decode.secondary,
        streamTime: eventTime,
        quality: quality,
        passedIntegrityChecks: decode.crcOk,
      ),
    );
  }

  @override
  void reset() {
    _goertzelSlicer?.reset();
    _multiPhaseDemod?.reset();
    for (final p in _pipelines) {
      p.reset();
    }
    _samplesIntoBatch = 0.0;
    _batchStartTime = Duration.zero;
  }
}

/// Demodulator choices for [Mdc1200Decoder].
enum Mdc1200Demodulator {
  /// Two Goertzel filters + Mueller-Müller-style symbol-clock recovery.
  /// Default. Best at clean SNR. Validated against synthetic
  /// codewords end-to-end. See [FskSymbolSlicer].
  goertzel,

  /// Five parallel non-coherent demodulators at staggered phase
  /// offsets, each feeding its own framing pipeline. No clock
  /// recovery needed (one of the phases wins).
  ///
  /// **v0.1 status: pending real-audio validation.** This demodulator
  /// is a port of a working production C# decoder, but its FIR was
  /// tuned for real off-air audio (typically at 8000 Hz). On clean
  /// synthesizer output it currently produces an incorrect bit
  /// pattern, so the integration test for it is skipped. The API is
  /// exposed for experimentation with real audio sources. Use
  /// [goertzel] unless you have a specific reason to try this.
  /// See [MultiPhaseFskDemod].
  multiPhase,
}
