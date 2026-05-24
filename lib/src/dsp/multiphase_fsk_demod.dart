// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;

/// Multi-phase non-coherent FSK demodulator for MDC-1200.
///
/// An alternative to the Goertzel-based [`FskSymbolSlicer`] for cases
/// where coherent clock recovery has trouble locking. This approach
/// sidesteps the clock-recovery problem by running multiple
/// demodulators in parallel at staggered phase offsets — whichever
/// happens to land on the correct symbol boundary wins.
///
/// ## Status: pending real-audio validation
///
/// **v0.1 ships this demodulator as API-available but unvalidated.**
/// The structure is a verbatim port of a working production C#
/// decoder that operates on real off-air audio (typically at 8000 Hz
/// sample rates). However, on this package's perfectly clean
/// synthesizer output the demod currently produces a doubled-period
/// bit pattern — the FIR's discriminator response to alternating
/// mark/space symbols differs from what it sees on band-limited FM
/// channel audio in practice. The Goertzel demodulator
/// ([Mdc1200Demodulator.goertzel], the default) is the validated
/// path; switch to multi-phase only if you have a known-good real
/// audio source and want to experiment.
///
/// The integration test for this demod is currently `skip`-marked
/// pending real-audio validation. If you have captured Motorola
/// bursts and can confirm or deny this demodulator's behavior, please
/// file an issue with the audio.
///
/// ## How it works
///
/// Five independent demodulators run concurrently. Each:
///
/// 1. Holds an oscillator phase `θ`, started at `i * (2π/5)` for
///    `i = 0..4`. So their phases are evenly distributed around the
///    unit circle.
/// 2. On every PCM sample, advances `θ` by `5 × (2π × 1200 / fs)` —
///    five times the symbol rate.
/// 3. When `θ` wraps past `2π`, the current sample value is captured
///    into a 10-deep ring buffer and the ring position advances.
/// 4. At specific ring positions (3 and 8), a linear combination of
///    past samples produces a "now" value and a "past" value. The
///    sign of `now - past` is the symbol bit.
///
/// Each demod produces a bit decision once per symbol period. The
/// five demods together produce five interleaved bit streams.
///
/// ## How the framing layer uses it
///
/// **Each demod's bit stream needs its own sync detector and framing
/// state.** Only one of the five phases happens to be aligned with
/// the actual transmitted symbol clock; that's the one whose stream
/// will see the sync word and produce coherent bits. The other four
/// produce noise. Trying to merge them all into one shift register
/// would corrupt the sync detection.
///
/// [Mdc1200Decoder] handles this by holding five parallel framing
/// pipelines when this demod is selected.
///
/// This is the same technique used in early-1980s embedded MDC-1200
/// hardware decoders: a fixed pipeline with no feedback loop, no
/// convergence behavior, no clock-recovery transient. Five 1×
/// receivers vs. one 5× receiver, trading constant CPU cost for
/// robustness.
///
/// ## Tuning
///
/// The combination coefficients `(-0.60, 0.97)` and the ring indices
/// `(1, 3)` vs `(7, 9)` are taken verbatim from a working production
/// decoder targeting 8000 Hz sample rates. The exact response at
/// other sample rates may differ; do not adjust without test data.
///
/// ## Reference
///
/// Algorithm structure derived from a working production MDC-1200
/// decoder. No code copied from multimon-ng or other GPL projects.
final class MultiPhaseFskDemod {
  /// Creates a multi-phase demod for audio at [sampleRate] Hz.
  MultiPhaseFskDemod({required this.sampleRate})
      : assert(sampleRate >= 4800,
            'sampleRate must be at least 4800 (4x baud)',) {
    _phaseIncrement = 5.0 * 2.0 * math.pi * 1200.0 / sampleRate;
    for (var i = 0; i < _numDemods; i++) {
      _phases[i] = i * (2.0 * math.pi / _numDemods);
      _ringStep[i] = i; // staggered starting ring positions
      _invert[i] = false;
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
  final List<bool> _invert = List<bool>.filled(_numDemods, false);

  /// Coefficients for the bit-decision FIR. Taken verbatim from a
  /// working production decoder; do not tune without test data.
  static const double _coefA = -0.60;
  static const double _coefB = 0.97;

  /// Process a buffer of samples, calling [onBit] for each bit
  /// decision. The callback receives the demodulator index (0..4) so
  /// the consumer can route bits from different phases to separate
  /// downstream pipelines (each phase needs its own sync detector and
  /// framing state — see [Mdc1200Decoder] for an example).
  ///
  /// With 5 demods each firing once per symbol period, that's
  /// `5 × (sampleRate / 1200)` callbacks for each `sampleRate / 1200`
  /// samples processed.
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
    var bit = vNow > vPast;
    if (_invert[d]) bit = !bit;
    onBit(d, bit ? 1 : 0);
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
      _invert[i] = false;
    }
  }
}
