// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;
import 'dart:typed_data';

import '../decoders/mdc1200/mdc1200_event.dart';
import '../dsp/crc16_mdc.dart';
import '../dsp/mdc1200_interleaver.dart';

/// Synthesizes test-grade MDC-1200 audio bursts for use in unit tests
/// and for verifying decoder behavior end-to-end.
///
/// ## What this generates
///
/// Full 112-bit interleaved MDC-1200 codewords matching the on-the-air
/// layout: data + CRC + 8 redundancy bytes (zero-filled), passed
/// through the 16×7 block interleaver, differentially encoded, and
/// modulated as FSK at 1200/1800 Hz. The decoder in this package
/// processes these as if they were real off-air audio.
///
/// What this does **not** simulate:
///
/// - Real noise (use additive Gaussian noise on top if you want a
///   noise stress test).
/// - Real Motorola convolutional-redundancy bytes (the 8 redundancy
///   bytes are zeroed). Decoders that use those bytes for FEC won't
///   see meaningful redundancy here. This decoder discards them.
/// - FM channel pre-emphasis / de-emphasis. The audio is flat.
/// - Squelch tail noise.
///
/// ## How it sounds
///
/// The synthesized burst is a short tone-pair (1200/1800 Hz) at 1200
/// baud with a leading preamble and a 40-bit sync word. At default
/// settings it's about 125 ms long for a single-codeword burst
/// (preamble 32 bits + sync 40 bits + codeword 112 bits + reference
/// bit ≈ 185 bits at 833 µs/bit ≈ 154 ms, plus configurable silence
/// padding).
///
/// ## Example
///
/// ```dart
/// final samples = Mdc1200Synthesizer.generate(
///   opcode: 0x01,
///   arg: 0x80,
///   unitId: 0xB147,
///   sampleRate: 22050,
/// );
/// // samples is a Float32List of mono PCM in -1.0..1.0
/// ```
final class Mdc1200Synthesizer {
  Mdc1200Synthesizer._();

  /// MDC-1200 sync pattern. Public for tests that want to inspect
  /// where in a synthesized buffer the sync occurred.
  static const int syncPattern = 0x07092a446f;

  /// Bits in the sync pattern.
  static const int syncPatternBits = 40;

  /// Default preamble length in bits. Real radios use 56 bits; we
  /// default to 32 for tests — long enough for the slicer's symbol
  /// clock to converge, short enough to keep test buffers small.
  static const int defaultPreambleBits = 32;

  /// Generate an MDC-1200 single-codeword burst.
  ///
  /// Returns mono PCM in -1.0..1.0 at the requested [sampleRate].
  ///
  /// [opcode] and [arg] are the first two bytes of the primary packet.
  /// [unitId] is the 16-bit unit identifier (high byte goes first
  /// over the air). [amplitude] controls peak level (0.0..1.0).
  /// [leadingSilenceMs] and [trailingSilenceMs] pad the burst — useful
  /// for testing that the decoder finds the burst within a longer
  /// buffer rather than relying on burst-aligned input.
  static Float32List generate({
    required int opcode,
    required int arg,
    required int unitId,
    int sampleRate = 22050,
    int preambleBits = defaultPreambleBits,
    double amplitude = 0.5,
    int leadingSilenceMs = 10,
    int trailingSilenceMs = 10,
  }) {
    assert(opcode >= 0 && opcode <= 0xFF, 'opcode must be a byte');
    assert(arg >= 0 && arg <= 0xFF, 'arg must be a byte');
    assert(unitId >= 0 && unitId <= 0xFFFF, 'unitId must be a 16-bit value');
    assert(amplitude > 0.0 && amplitude <= 1.0,
        'amplitude must be in (0, 1]',);

    final dataBits = _buildSinglePayloadBits(
      opcode: opcode,
      arg: arg,
      unitIdHigh: (unitId >> 8) & 0xFF,
      unitIdLow: unitId & 0xFF,
    );
    return _modulate(
      dataBits: dataBits,
      preambleBits: preambleBits,
      sampleRate: sampleRate,
      amplitude: amplitude,
      leadingSilenceMs: leadingSilenceMs,
      trailingSilenceMs: trailingSilenceMs,
    );
  }

  /// Generate an MDC-1200 double-codeword burst.
  ///
  /// Used for selective-call frames where a destination unit ID
  /// (and possibly other secondary data) follows the primary packet.
  static Float32List generateDouble({
    required int opcode,
    required int arg,
    required int unitId,
    required Uint8List secondaryBytes,
    int sampleRate = 22050,
    int preambleBits = defaultPreambleBits,
    double amplitude = 0.5,
    int leadingSilenceMs = 10,
    int trailingSilenceMs = 10,
  }) {
    assert(secondaryBytes.length == 4,
        'secondaryBytes must be exactly 4 bytes (was ${secondaryBytes.length})',);

    final dataBits = _buildDoublePayloadBits(
      opcode: opcode,
      arg: arg,
      unitIdHigh: (unitId >> 8) & 0xFF,
      unitIdLow: unitId & 0xFF,
      secondary: secondaryBytes,
    );
    return _modulate(
      dataBits: dataBits,
      preambleBits: preambleBits,
      sampleRate: sampleRate,
      amplitude: amplitude,
      leadingSilenceMs: leadingSilenceMs,
      trailingSilenceMs: trailingSilenceMs,
    );
  }

  /// Convenience: synthesize a PTT-ID burst from the given unit, for
  /// the most common test case.
  static Float32List ptt({required int unitId, int sampleRate = 22050}) {
    return generate(
      opcode: 0x01,
      arg: 0x80,
      unitId: unitId,
      sampleRate: sampleRate,
    );
  }

  /// Convenience: synthesize an emergency burst.
  static Float32List emergency({
    required int unitId,
    int arg = 0x80,
    int sampleRate = 22050,
  }) {
    return generate(
      opcode: 0x00,
      arg: arg,
      unitId: unitId,
      sampleRate: sampleRate,
    );
  }

  // ---------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------

  static List<int> _buildSinglePayloadBits({
    required int opcode,
    required int arg,
    required int unitIdHigh,
    required int unitIdLow,
  }) {
    final dataBytes = <int>[opcode, arg, unitIdHigh, unitIdLow];
    final crc = Mdc1200Crc.compute(dataBytes);

    // Build the 14-byte codeword payload: data + CRC + 8 redundancy
    // bytes (zeroed; real radios fill these with convolutional parity
    // but our decoder discards them anyway).
    final codewordBytes = <int>[
      ...dataBytes,
      crc & 0xFF, // CRC low byte first
      (crc >> 8) & 0xFF,
      0, 0, 0, 0, 0, 0, 0, 0, // 8 redundancy bytes
    ];
    assert(codewordBytes.length == Mdc1200Interleaver.codewordBytes);

    // Interleave to produce the 112 transmitted bits in order.
    return Mdc1200Interleaver.interleave(codewordBytes);
  }

  static List<int> _buildDoublePayloadBits({
    required int opcode,
    required int arg,
    required int unitIdHigh,
    required int unitIdLow,
    required Uint8List secondary,
  }) {
    // Build TWO interleaved 112-bit codewords back-to-back: primary,
    // then secondary. Real double-packet frames work this way — no
    // second preamble or sync word, just the second codeword
    // immediately after the first.
    final primary = <int>[opcode, arg, unitIdHigh, unitIdLow];
    final primaryCrc = Mdc1200Crc.compute(primary);
    final primaryCodeword = <int>[
      ...primary,
      primaryCrc & 0xFF,
      (primaryCrc >> 8) & 0xFF,
      0, 0, 0, 0, 0, 0, 0, 0,
    ];

    final secondaryCrc = Mdc1200Crc.compute(secondary);
    final secondaryCodeword = <int>[
      ...secondary,
      secondaryCrc & 0xFF,
      (secondaryCrc >> 8) & 0xFF,
      0, 0, 0, 0, 0, 0, 0, 0,
    ];

    return <int>[
      ...Mdc1200Interleaver.interleave(primaryCodeword),
      ...Mdc1200Interleaver.interleave(secondaryCodeword),
    ];
  }

  /// Build the full bit stream: preamble + sync + data, then
  /// differentially encode (XOR with previous) and modulate to PCM.
  static Float32List _modulate({
    required List<int> dataBits,
    required int preambleBits,
    required int sampleRate,
    required double amplitude,
    required int leadingSilenceMs,
    required int trailingSilenceMs,
  }) {
    // The preamble is data bits all set to 1. After differential
    // encoding (rawBits[i] = rawBits[i-1] XOR dataBits[i]), this
    // produces a sequence of alternating raw symbols — a square wave
    // at half the baud rate. That's the constant-tone preamble real
    // MDC-1200 transmits, and it's a strong reference signal for the
    // slicer's symbol-clock recovery to lock onto.
    final preamble = List<int>.filled(preambleBits, 1);
    final syncBits = _packIntToBitsMsbFirst(syncPattern, syncPatternBits);
    final allDataBits = <int>[...preamble, ...syncBits, ...dataBits];

    // Differential encode: rawBits[i] = rawBits[i-1] XOR dataBits[i].
    // Start with raw=0 (arbitrary but consistent with the decoder's
    // first-bit reference behavior).
    final rawBits = List<int>.filled(allDataBits.length, 0);
    var prev = 0;
    for (var i = 0; i < allDataBits.length; i++) {
      final r = prev ^ allDataBits[i];
      rawBits[i] = r;
      prev = r;
    }

    // The decoder uses the very first raw bit as its differential
    // reference (it doesn't emit a decoded bit for it), so to make
    // sure the first DATA bit recovered by the decoder is dataBits[0]
    // and not dataBits[1], we prepend one extra raw bit to act as the
    // reference. Choose 0 so that the first sliced symbol after
    // differential decode equals rawBits[0] XOR 0 = rawBits[0] = the
    // synthesizer's prev-XOR-allDataBits[0] = 0 XOR allDataBits[0] =
    // allDataBits[0]. The slicer will see this extra symbol and treat
    // it as the differential reference.
    final rawBitsWithRef = <int>[0, ...rawBits];

    // Modulate: each bit becomes one symbol-period of tone, mark for 1
    // and space for 0. Use phase-continuous switching to avoid
    // discontinuities (real MDC-1200 is MSK; this is a close enough
    // approximation for synthetic test signals).
    final samplesPerSymbol = sampleRate / 1200.0;
    final totalSymbolSamples =
        (rawBitsWithRef.length * samplesPerSymbol).round();
    final leadSamples = (leadingSilenceMs * sampleRate / 1000).round();
    final trailSamples = (trailingSilenceMs * sampleRate / 1000).round();
    final out = Float32List(leadSamples + totalSymbolSamples + trailSamples);

    var phase = 0.0;
    var sampleIdx = leadSamples;
    // Track symbol boundaries with double-precision running counter to
    // avoid drift from per-symbol rounding. nextBoundary is the
    // absolute sample index (within the tone region) where the current
    // symbol ends.
    var nextBoundary = samplesPerSymbol;

    for (var bitIdx = 0; bitIdx < rawBitsWithRef.length; bitIdx++) {
      final f = rawBitsWithRef[bitIdx] == 1 ? 1200.0 : 1800.0;
      final dPhase = 2.0 * math.pi * f / sampleRate;
      // Cap end at the last tone sample so we don't write into the
      // trailing-silence region.
      final endSample = leadSamples +
          (nextBoundary > totalSymbolSamples
              ? totalSymbolSamples
              : nextBoundary.round());
      while (sampleIdx < endSample) {
        out[sampleIdx] = amplitude * math.sin(phase);
        phase += dPhase;
        if (phase > 2.0 * math.pi) phase -= 2.0 * math.pi;
        sampleIdx++;
      }
      nextBoundary += samplesPerSymbol;
    }

    return out;
  }

  static List<int> _packIntToBitsMsbFirst(int value, int width) {
    final bits = <int>[];
    for (var i = width - 1; i >= 0; i--) {
      bits.add((value >> i) & 1);
    }
    return bits;
  }
}

/// Maps a known [Mdc1200Opcode] to a typical `(opcode, arg)` pair for
/// synthesis. Convenience for tests that want to drive the decoder
/// with a specific opcode by name.
({int opcode, int arg}) opcodeBytesFor(Mdc1200Opcode op) {
  return switch (op) {
    Mdc1200Opcode.pttId => (opcode: 0x01, arg: 0x80),
    Mdc1200Opcode.emergency => (opcode: 0x00, arg: 0x80),
    Mdc1200Opcode.emergencyAck => (opcode: 0x20, arg: 0x00),
    Mdc1200Opcode.radioCheck => (opcode: 0x63, arg: 0x85),
    Mdc1200Opcode.radioCheckAck => (opcode: 0x03, arg: 0x00),
    Mdc1200Opcode.statusRequest => (opcode: 0x22, arg: 0x06),
    Mdc1200Opcode.statusResponse => (opcode: 0x06, arg: 0x01),
    Mdc1200Opcode.message => (opcode: 0x07, arg: 0x01),
    Mdc1200Opcode.messageAck => (opcode: 0x23, arg: 0x00),
    Mdc1200Opcode.remoteMonitor => (opcode: 0x11, arg: 0x8A),
    Mdc1200Opcode.remoteInhibit => (opcode: 0x2B, arg: 0x00),
    Mdc1200Opcode.remoteInhibitAck => (opcode: 0x0B, arg: 0x00),
    Mdc1200Opcode.rtt => (opcode: 0x40, arg: 0x01),
    Mdc1200Opcode.rttAck => (opcode: 0x23, arg: 0x00),
    Mdc1200Opcode.doublePacket => (opcode: 0x35, arg: 0x89),
    Mdc1200Opcode.callAlertAckExpected => (opcode: 0x83, arg: 0x0D),
    Mdc1200Opcode.callAlertNoAckExpected => (opcode: 0x81, arg: 0x0D),
    Mdc1200Opcode.callAlertAck => (opcode: 0xA0, arg: 0x00),
    Mdc1200Opcode.selectiveCall => (opcode: 0x80, arg: 0x89),
    Mdc1200Opcode.unknown =>
      throw ArgumentError('Cannot synthesize an "unknown" opcode'),
  };
}
