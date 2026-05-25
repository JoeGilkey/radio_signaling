// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// Streaming C4FM symbol slicer for P25 Phase 1 detection.
///
/// ## What this is
///
/// C4FM is the modulation used by P25 Phase 1 subscriber units. Four
/// discrete frequency deviations carry pairs of bits ("dibits"):
///
/// | Dibit | Deviation |
/// | ----- | --------- |
/// | `00`  | +600 Hz   |
/// | `01`  | +1800 Hz  |
/// | `10`  | -600 Hz   |
/// | `11`  | -1800 Hz  |
///
/// In FDNY's TPS application the C4FM signal lives over an analog FM
/// channel — the audio that comes out of the FM discriminator is
/// proportional to the C4FM signal's instantaneous frequency
/// deviation. So this slicer reads audio samples (representing
/// frequency deviation), and at each symbol time decides which of
/// the four deviation levels the signal is closest to.
///
/// ## Detection scope (Phase 1)
///
/// This v0.2.0 Phase 1 implementation is **deliberately simplified**.
/// It's designed for *detection* of clean P25 bursts at reasonable
/// SNR, not for full P25 reception:
///
/// - No matched filter (root raised cosine). At clean SNR the
///   straight-sampled output is enough for sync detection.
/// - No symbol-clock recovery loop. Instead, the slicer can be run
///   in multiple parallel instances at staggered phase offsets,
///   similar to the multi-phase MDC decoder — whichever phase aligns
///   with the transmitted symbol clock will produce coherent dibits
///   that match the P25 frame sync.
/// - Adaptive level estimation tracks the signal envelope and sets
///   slicer thresholds at ±half the estimated peak deviation.
///
/// Phase 2 (full P25 decoder) will replace this with a proper
/// matched-filter implementation and a Gardner-style symbol-clock
/// recovery loop.
///
/// ## Sample rate
///
/// Default sample rate is 48 kHz, which gives 10 samples per symbol
/// at 4800 baud — comfortable margin. At 22050 Hz (the MDC default)
/// we'd have ~4.6 samples per symbol, which is at the edge of where
/// even the simplest sampler can pick out the four levels reliably.
///
/// ## Reference
///
/// C4FM modulation parameters per TIA-102.BAAA section 3 (P25 Phase 1
/// Common Air Interface). Symbol mapping per TIA-102.BAAA Table 4.
/// No code copied from any GPL implementation; algorithms are
/// straightforward and not original to this package.
final class C4fmSymbolSlicer {
  /// Creates a slicer for audio at [sampleRate] Hz.
  ///
  /// [phaseOffset] specifies the initial sampling-instant offset
  /// within the symbol period, as a fraction in `[0, 1)`. Use 0 for
  /// a single slicer, or stagger multiple slicers at offsets like
  /// `[0, 0.2, 0.4, 0.6, 0.8]` for parallel-phase detection.
  C4fmSymbolSlicer({
    this.sampleRate = 48000,
    this.symbolRate = 4800,
    double phaseOffset = 0.0,
  })  : assert(sampleRate >= 19200,
            'sampleRate must be at least 4× symbolRate',),
        assert(phaseOffset >= 0.0 && phaseOffset < 1.0,
            'phaseOffset must be in [0, 1)',),
        _samplesPerSymbol = sampleRate / symbolRate,
        _phaseOffset = phaseOffset,
        _nextSampleInstant = phaseOffset * (sampleRate / symbolRate);

  /// Sample rate of incoming PCM audio.
  final int sampleRate;

  /// Symbol rate (C4FM is 4800 baud for P25 Phase 1).
  final int symbolRate;

  final double _samplesPerSymbol;
  final double _phaseOffset;

  /// Running count of samples consumed since reset.
  double _samplesConsumed = 0.0;

  /// Next sample index at which to perform a symbol decision.
  /// Floating-point because [_samplesPerSymbol] is generally not an
  /// integer (e.g. 22050/4800 ≈ 4.59), and we accumulate the
  /// fractional offset to track the true symbol clock.
  double _nextSampleInstant;

  /// Adaptive level tracker. Holds a running estimate of the peak
  /// positive and negative deviation from zero. Thresholds for the
  /// 4-level slicer are placed at ±half the peak (between the outer
  /// and inner symbol levels) and at zero.
  double _peakPos = 0.0;
  double _peakNeg = 0.0;

  /// Time constant for the peak tracker, in samples. Decays the
  /// tracked peak slowly so transient excursions don't dominate.
  static const double _peakDecayRate = 0.9995;

  /// Process [samples], calling [onDibit] for each symbol decision.
  /// The dibit values are 0..3, MSB-first interpretation per the
  /// C4FM mapping table in the class docs.
  void process(
    List<double> samples,
    int start,
    int end,
    void Function(int dibit) onDibit,
  ) {
    for (var i = start; i < end; i++) {
      final v = samples[i];

      // Update adaptive peak tracking.
      if (v > _peakPos) {
        _peakPos = v;
      } else {
        _peakPos *= _peakDecayRate;
      }
      if (v < _peakNeg) {
        _peakNeg = v;
      } else {
        _peakNeg *= _peakDecayRate;
      }

      // If we've reached the next symbol-sampling instant, slice
      // and emit. Use the fractional sample counter to track the
      // exact symbol-clock phase across non-integer
      // samples-per-symbol ratios.
      if (_samplesConsumed >= _nextSampleInstant) {
        final dibit = _sliceLevel(v);
        onDibit(dibit);
        _nextSampleInstant += _samplesPerSymbol;
      }
      _samplesConsumed += 1.0;
    }
  }

  /// Map a sample value to one of the four C4FM dibit symbols.
  ///
  /// Thresholds are placed midway between the outer (±peak) and
  /// inner (±peak/3) levels — i.e. at ±(2/3)·peak. Since the
  /// nominal C4FM inner deviation is +600 Hz and outer is +1800 Hz,
  /// the "inner" level is 1/3 of the "outer" level, and the
  /// midpoint between them is 2/3 of the outer level (i.e.
  /// ±1200 Hz nominal).
  int _sliceLevel(double v) {
    // Use the running peak estimate as the outer-symbol level.
    // Thresholds at zero and ±(2/3)·peak.
    final posPeak = _peakPos > 0.001 ? _peakPos : 1.0;
    final negPeak = _peakNeg < -0.001 ? _peakNeg : -1.0;
    final outerThresholdPos = posPeak * 2.0 / 3.0;
    final outerThresholdNeg = negPeak * 2.0 / 3.0;

    // Map to dibit per the C4FM convention:
    //   v > outerThresholdPos  → +3 (dibit 01)
    //   0 < v ≤ outerThresholdPos → +1 (dibit 00)
    //   outerThresholdNeg ≤ v < 0 → -1 (dibit 10)
    //   v < outerThresholdNeg → -3 (dibit 11)
    if (v > outerThresholdPos) {
      return 0x1; // +3
    } else if (v >= 0) {
      return 0x0; // +1
    } else if (v > outerThresholdNeg) {
      return 0x2; // -1
    } else {
      return 0x3; // -3
    }
  }

  /// Reset the slicer state. Doesn't change the configured sample
  /// rate or phase offset.
  void reset() {
    _samplesConsumed = 0.0;
    _nextSampleInstant = _phaseOffset * _samplesPerSymbol;
    _peakPos = 0.0;
    _peakNeg = 0.0;
  }
}

/// Map a dibit value (0..3) to its nominal C4FM symbol level
/// (+1, +3, -1, -3 in units of the inner-symbol deviation).
///
/// Uses the standard P25 (TIA-102) bit-pattern to deviation mapping:
///   00 → -3 (-1800 Hz deviation, "high negative")
///   01 → +3 (+1800 Hz deviation, "high positive")
///   10 → -1 (-600 Hz deviation, "low negative")
///   11 → +1 (+600 Hz deviation, "low positive")
///
/// Use for synthesis or for level-based reasoning about the slicer's
/// expected output.
int c4fmDibitToSymbol(int dibit) {
  assert(dibit >= 0 && dibit <= 3, 'dibit must be 0..3');
  return switch (dibit) {
    0x0 => -3, // 00: -1800 Hz deviation
    0x1 => 3, // 01: +1800 Hz deviation
    0x2 => -1, // 10: -600 Hz deviation
    _ => 1, // 11: +600 Hz deviation
  };
}

/// Inverse of [c4fmDibitToSymbol]: map a symbol level back to dibit.
int c4fmSymbolToDibit(int symbol) {
  return switch (symbol) {
    -3 => 0x0,
    3 => 0x1,
    -1 => 0x2,
    1 => 0x3,
    _ => throw ArgumentError('Invalid C4FM symbol level: $symbol'),
  };
}

/// Constants for the P25 Phase 1 frame sync pattern.
final class P25FrameSync {
  P25FrameSync._();

  /// The 48-bit P25 frame sync pattern.
  static const int pattern = 0x5575F5FF77FF;

  /// Bit length of the frame sync.
  static const int patternBits = 48;

  /// Dibit length of the frame sync.
  static const int patternDibits = 24;

  /// Suggested bit-error tolerance for sync detection. With a 48-bit
  /// pattern and a uniform random bit stream, tolerance 4 gives a
  /// false-sync rate of about C(48,0..4)/2^48 ≈ 5e-10 per bit, or
  /// about one false sync per 11 hours of continuous random audio
  /// at 4800 baud (9600 bps).
  static const int defaultTolerance = 4;
}
