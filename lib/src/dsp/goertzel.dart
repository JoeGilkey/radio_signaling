// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;

/// Single-frequency tone-energy estimator via the Goertzel algorithm.
///
/// Goertzel is a numerically-efficient way to compute one bin of the
/// DFT: for our purposes, the energy at a target frequency over a fixed
/// block of samples. It's the canonical choice for FSK demodulation
/// because we only need to know "how much 1200 Hz energy and how much
/// 1800 Hz energy is in this symbol window," not a full spectrum.
///
/// ## Math
///
/// Given a target frequency `f` and sample rate `fs`, the algorithm
/// computes coefficient `k = 2*cos(2*pi*f/fs)` once and then runs a
/// two-tap IIR per sample:
///
/// ```
///   s[n] = x[n] + k * s[n-1] - s[n-2]
/// ```
///
/// After `N` samples, the magnitude-squared at frequency `f` is
/// `s[N-1]^2 - k * s[N-1] * s[N-2] + s[N-2]^2`.
///
/// We expose this as a sliding-block API: the caller calls [reset] at
/// the start of each block, [feed] for each sample, and [magnitudeSquared]
/// at the end. This avoids overlap-add complexity in the caller — a
/// fresh Goertzel block per symbol is cheap.
///
/// ## References
///
/// - Goertzel, G. (1958). "An Algorithm for the Evaluation of Finite
///   Trigonometric Series." American Mathematical Monthly, 65(1).
/// - Texas Instruments SPRA066 (1996), "Modified Goertzel Algorithm in
///   DTMF Detection Using the TMS320C80." Reference only — TI's
///   implementation is not copied here.
final class GoertzelFilter {
  /// Creates a Goertzel filter tuned to [targetFrequency] Hz at
  /// [sampleRate] Hz.
  GoertzelFilter({
    required double targetFrequency,
    required int sampleRate,
  })  : assert(targetFrequency > 0, 'targetFrequency must be positive'),
        assert(sampleRate > 0, 'sampleRate must be positive'),
        assert(
          targetFrequency < sampleRate / 2,
          'targetFrequency must be below Nyquist',
        ),
        _coeff = 2.0 *
            math.cos(2.0 * math.pi * targetFrequency / sampleRate);

  final double _coeff;

  double _s1 = 0.0;
  double _s2 = 0.0;
  int _n = 0;

  /// The IIR coefficient `2*cos(2*pi*f/fs)`. Exposed for debugging.
  double get coefficient => _coeff;

  /// Number of samples fed since the last [reset].
  int get sampleCount => _n;

  /// Clears the internal state. Call before each block.
  void reset() {
    _s1 = 0.0;
    _s2 = 0.0;
    _n = 0;
  }

  /// Feed one sample.
  void feed(double x) {
    final s0 = x + _coeff * _s1 - _s2;
    _s2 = _s1;
    _s1 = s0;
    _n++;
  }

  /// Feed a range of samples. Equivalent to a loop of [feed] but avoids
  /// per-call overhead, which matters when blocks are short.
  void feedRange(List<double> samples, int start, int end) {
    var s1 = _s1;
    var s2 = _s2;
    final k = _coeff;
    for (var i = start; i < end; i++) {
      final s0 = samples[i] + k * s1 - s2;
      s2 = s1;
      s1 = s0;
    }
    _s1 = s1;
    _s2 = s2;
    _n += end - start;
  }

  /// Magnitude-squared at the target frequency, computed from current
  /// internal state.
  ///
  /// Returns 0.0 if no samples have been fed since [reset].
  double magnitudeSquared() {
    if (_n == 0) return 0.0;
    return _s1 * _s1 + _s2 * _s2 - _coeff * _s1 * _s2;
  }

  /// Normalized magnitude-squared, dividing by the number of samples in
  /// the block. Useful for comparing energy across blocks of different
  /// length, or for thresholding independent of block size.
  double normalizedMagnitudeSquared() {
    if (_n == 0) return 0.0;
    return magnitudeSquared() / _n;
  }
}
