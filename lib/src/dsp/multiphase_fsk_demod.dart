// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;

/// Multi-phase non-coherent FSK demodulator for MDC-1200.
///
/// Five parallel demodulators at staggered phase offsets pull bit
/// decisions from a 10-deep ring buffer of audio samples. Each
/// demodulator emits a bit decision once per symbol period (1200
/// times per second at the MDC baud rate); the consumer routes bits
/// from each demod to its own framing pipeline downstream.
///
/// ## Why multi-phase
///
/// Coherent FSK clock recovery (the Goertzel + Mueller-Müller path)
/// needs to lock to the symbol clock from the preamble. On clean
/// synthetic signals it locks reliably; on real off-air audio with
/// noise, DC offset, and amplitude variation, it often fails. The
/// multi-phase approach sidesteps the lock problem: with five
/// demodulators 72° apart in phase, one of them will already be
/// aligned with the actual symbol clock — that one produces coherent
/// bits, the rest produce noise that fails the sync check downstream.
///
/// ## Algorithm
///
/// Per demodulator `d` of 5:
///
/// 1. Hold accumulated oscillator phase `θ_d`, initialized to
///    `d · (2π/5)` so the five start evenly distributed.
/// 2. On every PCM sample, advance `θ_d` by
///    `5 × (2π × baud_Hz / fs)`. The factor of 5 comes from sampling
///    the ring buffer 5× per symbol (= 10 ring positions over 2
///    symbol periods).
/// 3. When `θ_d` wraps past `2π`, advance the ring step (mod 10),
///    store the current audio sample in `ring[step]`, and reset
///    `θ_d` by subtracting `2π`.
/// 4. At ring steps 3 and 8, run a 2-tap frequency-discriminator
///    FIR: compute a "now" value from `ring[step]` and `ring[step-2]`,
///    and a "past" value from samples two symbol periods earlier.
///    The sign of `now - past` is the bit.
///
/// The result is a sequence of data bits in the air-protocol sense —
/// **not** differentially-encoded raw symbols. Framing downstream
/// uses these bits directly for sync-word matching and codeword
/// collection.
///
/// ## FIR coefficients
///
/// The combination `-0.60 · s(now) + 0.97 · s(past)` evaluates how
/// the phase has rotated between two samples taken 2 ring-steps
/// (≈ 333 µs) apart. For a 1200 Hz tone that phase delta is 144°;
/// for 1800 Hz it's 216°. The coefficients are chosen so that the
/// "now" and "past" sums differ in sign depending on which tone is
/// present. Taken verbatim from a working production MDC-1200
/// decoder; do not adjust without test data.
///
/// ## Polarity / inversion
///
/// This demodulator emits bits with one consistent polarity
/// (1200 Hz → 1, 1800 Hz → 0). On some real-world audio paths the
/// FM discriminator polarity is reversed, in which case the
/// framing layer detects an inverted sync match and inverts its own
/// view of subsequent bits. Inversion is handled downstream — this
/// demod is polarity-stateless.
///
/// ## Reference
///
/// Algorithm structure derived from a working production MDC-1200
/// decoder, verified by running a Python port against four real
/// off-air recordings. No code copied from multimon-ng or any GPL
/// project.
final class MultiPhaseFskDemod {
  /// Creates a multi-phase demod for audio at [sampleRate] Hz.
  ///
  /// [sampleRate] must be at least 4× the MDC baud rate (= 4800 Hz).
  /// At lower rates the ring buffer's 10 positions per 2 symbol
  /// periods can't span the audio data needed.
  MultiPhaseFskDemod({required this.sampleRate})
      : assert(sampleRate >= 4800,
            'sampleRate must be at least 4800 (4x baud)',) {
    _phaseIncrement = 5.0 * 2.0 * math.pi * 1200.0 / sampleRate;
    for (var i = 0; i < _numDemods; i++) {
      _phases[i] = i * (2.0 * math.pi / _numDemods);
      _ringStep[i] = i;
    }
  }

  /// Sample rate in Hz.
  final int sampleRate;

  /// Number of parallel demodulators (5 = staggered every 72° of phase).
  static const int _numDemods = 5;

  /// Ring buffer depth.
  static const int _ringDepth = 10;

  late final double _phaseIncrement;

  // Per-demodulator state.
  final List<double> _phases = List<double>.filled(_numDemods, 0.0);
  final List<int> _ringStep = List<int>.filled(_numDemods, 0);
  final List<List<double>> _ringBuffers = List<List<double>>.generate(
    _numDemods,
    (_) => List<double>.filled(_ringDepth, 0.0),
  );

  /// FIR coefficients for the bit-decision filter. Taken verbatim from
  /// a working production decoder; do not tune without test data.
  static const double _coefA = -0.60;
  static const double _coefB = 0.97;

  /// Process a buffer of samples, calling [onBit] for each bit
  /// decision. The callback receives the demodulator index (0..4) so
  /// the consumer can route bits from different phases to separate
  /// downstream framing pipelines.
  ///
  /// With 5 demods each firing once per symbol period, that's
  /// `5 × baud_Hz` callbacks per second.
  void process(
    List<double> samples,
    int start,
    int end,
    void Function(int demodIndex, int bit) onBit,
  ) {
    for (var s = start; s < end; s++) {
      final value = samples[s];
      for (var d = 0; d < _numDemods; d++) {
        _phases[d] += _phaseIncrement;
        if (_phases[d] > 2.0 * math.pi) {
          // Wrap. Advance the ring buffer, store the sample.
          _ringStep[d]++;
          if (_ringStep[d] > _ringDepth - 1) _ringStep[d] = 0;
          _ringBuffers[d][_ringStep[d]] = value;

          // At ring positions 3 and 8 we have enough past data to
          // compute a bit decision.
          final step = _ringStep[d];
          if (step == 3 || step == 8) {
            _emitBitDecision(d, step, onBit);
          }

          _phases[d] -= 2.0 * math.pi;
        }
      }
    }
  }

  void _emitBitDecision(
    int d,
    int step,
    void Function(int demodIndex, int bit) onBit,
  ) {
    final ring = _ringBuffers[d];
    double vNow;
    double vPast;
    if (step == 3) {
      vNow = _coefA * ring[3] + _coefB * ring[1];
      vPast = _coefA * ring[7] + _coefB * ring[9];
    } else {
      // step == 8
      vNow = _coefA * ring[8] + _coefB * ring[6];
      vPast = _coefA * ring[2] + _coefB * ring[4];
    }
    final bit = vNow > vPast ? 1 : 0;
    onBit(d, bit);
  }

  /// Number of parallel demod streams. The consumer will need this
  /// many independent framing pipelines downstream.
  int get streamCount => _numDemods;

  /// Clears all internal state.
  void reset() {
    for (var i = 0; i < _numDemods; i++) {
      _phases[i] = i * (2.0 * math.pi / _numDemods);
      _ringStep[i] = i;
      for (var j = 0; j < _ringDepth; j++) {
        _ringBuffers[i][j] = 0.0;
      }
    }
  }
}
