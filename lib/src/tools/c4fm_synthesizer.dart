// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;
import 'dart:typed_data';

import '../dsp/bch_63_16.dart';
import '../dsp/c4fm_symbol_slicer.dart';

/// Synthesizes test-grade C4FM audio bursts approximating P25 Phase 1
/// over an analog FM channel — what a TPS burst looks like at the
/// audio output of an FM discriminator.
///
/// ## What this generates
///
/// A rectangular-pulse C4FM signal at 4800 baud, where each dibit
/// produces a constant audio level proportional to the nominal
/// C4FM frequency deviation:
///
/// | Dibit | Audio level (normalized) |
/// | ----- | ------------------------ |
/// | `00`  | +0.333 (+600 Hz nom.)    |
/// | `01`  | +1.000 (+1800 Hz nom.)   |
/// | `10`  | -0.333 (-600 Hz nom.)    |
/// | `11`  | -1.000 (-1800 Hz nom.)   |
///
/// ## What this is NOT
///
/// This synthesizer is for testing the [C4fmSymbolSlicer] and
/// downstream framing — **not** for transmitting on-the-air. Real
/// C4FM signals are pulse-shaped (root raised cosine, β≈0.2) and
/// have continuous-envelope frequency modulation rather than
/// rectangular pulses. The slicer in v0.2.0 Phase 1 is built to
/// work on both rectangular and (eventually) shaped signals; this
/// synthesizer covers the rectangular case for round-trip tests.
///
/// Phase 2 will add a shaped-pulse synthesizer that matches the
/// real on-the-air signal more closely.
final class C4fmSynthesizer {
  C4fmSynthesizer._();

  /// Synthesize a P25-style burst with frame sync + NID + filler.
  ///
  /// [nac] is the 12-bit Network Access Code (default `0x293`, the
  /// P25 default NAC). [duid] is the 4-bit Data Unit ID; common
  /// values are `0x7` for TSBK (control), `0x0` for HDU (header),
  /// `0x5` and `0xA` for LDU1/LDU2 (voice).
  ///
  /// [preambleDibits] dibits of random data precede the frame sync
  /// to give the slicer time to lock its level tracker.
  /// [postSyncDibits] dibits of filler follow the NID to complete
  /// the burst (in real signals this would be the data unit
  /// payload — we use random data here since this synthesizer is
  /// for testing detection, not full decoding).
  ///
  /// Returns Float32 PCM at [sampleRate], normalized to ±1.0.
  static Float32List generate({
    int nac = 0x293,
    int duid = 0x7,
    int sampleRate = 48000,
    int preambleDibits = 50,
    int postSyncDibits = 100,
    int leadingSilenceMs = 10,
    int trailingSilenceMs = 10,
    double amplitude = 0.7,
    int? randomSeed,
  }) {
    assert(nac >= 0 && nac <= 0xFFF, 'nac must be 12-bit');
    assert(duid >= 0 && duid <= 0xF, 'duid must be 4-bit');
    assert(amplitude > 0.0 && amplitude <= 1.0,
        'amplitude must be in (0, 1]',);

    final random = math.Random(randomSeed ?? 0x70730001);

    // Build the burst dibit sequence:
    //   [preamble: random dibits]
    //   [frame sync: 24 dibits]
    //   [NID: 32 dibits (64 bits packed 2 bits each MSB-first)]
    //   [post-sync: random dibits]
    final dibits = <int>[];

    // Preamble: random dibits to let level tracker warm up.
    for (var i = 0; i < preambleDibits; i++) {
      dibits.add(random.nextInt(4));
    }

    // Frame sync: convert P25FrameSync.pattern into 24 dibits MSB-first.
    for (var i = P25FrameSync.patternBits - 2; i >= 0; i -= 2) {
      dibits.add((P25FrameSync.pattern >> i) & 0x3);
    }

    // NID: build it from NAC + DUID + BCH + parity.
    // We assemble the 64 NID bits MSB-first in a list, then group
    // them into dibits. Avoids needing 64-bit integer precision
    // (which doesn't exist on JS).
    final data16 = (nac << 4) | duid;
    final parity47 = Bch63_16.encode(data16);

    final nidBits = <int>[];
    // 16 data bits MSB-first
    for (var i = 15; i >= 0; i--) {
      nidBits.add((data16 >> i) & 1);
    }
    // 47 BCH parity bits MSB-first
    for (var i = 46; i >= 0; i--) {
      nidBits.add((parity47 >> i) & 1);
    }
    // 1 overall parity bit = XOR of all 63 codeword bits
    var overallParity = 0;
    for (final b in nidBits) {
      overallParity ^= b;
    }
    nidBits.add(overallParity);

    assert(nidBits.length == 64, 'NID must be exactly 64 bits');

    // Group into 32 dibits, MSB-first within each dibit.
    for (var i = 0; i < 64; i += 2) {
      dibits.add((nidBits[i] << 1) | nidBits[i + 1]);
    }

    // Post-sync: random dibits.
    for (var i = 0; i < postSyncDibits; i++) {
      dibits.add(random.nextInt(4));
    }

    // Convert dibits to audio samples.
    return _modulate(
      dibits: dibits,
      sampleRate: sampleRate,
      amplitude: amplitude,
      leadingSilenceMs: leadingSilenceMs,
      trailingSilenceMs: trailingSilenceMs,
    );
  }

  /// Synthesize an arbitrary dibit sequence. Used by tests that need
  /// control over the exact bits, like sliding-window or partial-burst
  /// tests.
  static Float32List generateRawDibits({
    required List<int> dibits,
    int sampleRate = 48000,
    int leadingSilenceMs = 10,
    int trailingSilenceMs = 10,
    double amplitude = 0.7,
  }) {
    return _modulate(
      dibits: dibits,
      sampleRate: sampleRate,
      amplitude: amplitude,
      leadingSilenceMs: leadingSilenceMs,
      trailingSilenceMs: trailingSilenceMs,
    );
  }

  /// Modulate a sequence of dibits to PCM with rectangular pulses.
  static Float32List _modulate({
    required List<int> dibits,
    required int sampleRate,
    required double amplitude,
    required int leadingSilenceMs,
    required int trailingSilenceMs,
  }) {
    const symbolRate = 4800;
    final samplesPerSymbol = sampleRate / symbolRate;
    final leadingSilence = (sampleRate * leadingSilenceMs ~/ 1000);
    final trailingSilence = (sampleRate * trailingSilenceMs ~/ 1000);

    // Estimate total length and allocate.
    final dataSamples = (dibits.length * samplesPerSymbol).ceil();
    final totalSamples = leadingSilence + dataSamples + trailingSilence;
    final out = Float32List(totalSamples);

    var idx = leadingSilence;

    // For each dibit, write samplesPerSymbol samples at its level.
    // Track fractional samples-per-symbol so we don't drift.
    var samplesEmitted = 0.0;
    for (final dibit in dibits) {
      final symbol = c4fmDibitToSymbol(dibit); // ∈ {-3, -1, +1, +3}
      final level = amplitude * (symbol / 3.0); // normalize to ±amp
      final targetSamples = samplesEmitted + samplesPerSymbol;
      final endIdx = leadingSilence + targetSamples.floor();
      for (var i = idx; i < endIdx && i < out.length; i++) {
        out[i] = level;
      }
      idx = endIdx;
      samplesEmitted = targetSamples;
    }

    // Trailing silence is implicit (Float32List is zero-initialized).
    return out;
  }
}
