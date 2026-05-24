// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'goertzel.dart';

/// Slices an incoming PCM stream into FSK symbols (bits) using two
/// Goertzel filters and a feedback-tracked symbol clock.
///
/// ## Design
///
/// For each symbol period, we compute Goertzel energy at the mark
/// frequency (logical 1) and the space frequency (logical 0) over a
/// window of one symbol's worth of samples. The bit decision is the
/// larger energy; the symbol confidence is the energy ratio.
///
/// The symbol clock is tracked by Mueller-Müller's timing-error
/// principle, adapted for our oversampling regime (~18 samples/symbol
/// at 22050 Hz / 1200 baud). Rather than continuously interpolating to
/// fractional-sample positions — overkill at this oversampling — we
/// integer-step the symbol boundary by ±1 sample per symbol when the
/// timing error exceeds a small dead-band. This converges in 3–5
/// symbols on a clean preamble and stays locked through a typical
/// 112-bit MDC-1200 frame.
///
/// The timing error is derived from intra-symbol energy balance: if the
/// first and second halves of the symbol have roughly equal energy at
/// the winning tone, timing is correct. If the second half is stronger,
/// we sampled early; if the first half is stronger, we sampled late.
///
/// ## Why not pure Mueller-Müller fractional-sample tracking?
///
/// M-M's standard formulation assumes a baseband binary signal at
/// 1–2 samples/symbol. Our signal is a passband FSK tone at ~18
/// samples/symbol; the relevant decision quantity is tone *energy*,
/// not symbol *amplitude*. Adapting M-M's error metric to energy
/// works well and avoids the polyphase resampler that fractional-step
/// M-M would otherwise need. Discussed further in the package README.
///
/// ## References
///
/// - Mueller, K. and Müller, M. (1976). "Timing Recovery in Digital
///   Synchronous Data Receivers." IEEE Trans. Communications, 24(5).
///   Reference only — original implementation in this file.
final class FskSymbolSlicer {
  /// Creates a slicer for binary FSK at [markFrequency] (bit 1) and
  /// [spaceFrequency] (bit 0), modulated at [baud] baud and sampled at
  /// [sampleRate] Hz.
  FskSymbolSlicer({
    required this.sampleRate,
    required this.baud,
    required double markFrequency,
    required double spaceFrequency,
  })  : _samplesPerSymbol = sampleRate / baud,
        _markFilter = GoertzelFilter(
          targetFrequency: markFrequency,
          sampleRate: sampleRate,
        ),
        _spaceFilter = GoertzelFilter(
          targetFrequency: spaceFrequency,
          sampleRate: sampleRate,
        ) {
    assert(sampleRate > 0, 'sampleRate must be positive');
    assert(baud > 0, 'baud must be positive');
    assert(
      _samplesPerSymbol >= 4.0,
      'sample rate must be at least 4x baud for FSK decoding '
      '(got ${_samplesPerSymbol.toStringAsFixed(2)} samples/symbol)',
    );
  }

  /// Sample rate in Hz.
  final int sampleRate;

  /// Modulation rate in baud (symbols/second).
  final int baud;

  final double _samplesPerSymbol;
  final GoertzelFilter _markFilter;
  final GoertzelFilter _spaceFilter;

  // Working buffer for the symbol energy window. Grows on demand;
  // cleared each symbol. We avoid Float32List here because the buffer
  // length varies symbol-to-symbol with timing nudges.
  final List<double> _symbolBuffer = <double>[];

  // Accumulated fractional sample position. Each time this passes
  // _samplesPerSymbol (adjusted by _timingNudge) we emit a symbol.
  double _phase = 0.0;

  // Per-symbol timing nudge applied next decision, in samples.
  // Set by the timing-error detector; cleared after application.
  double _timingNudge = 0.0;

  // Running average of recent symbol quality.
  double _qualityEma = 0.0;
  static const double _qualityEmaAlpha = 0.2;

  /// Samples per symbol at the configured rate. Useful for callers that
  /// need to allocate buffers proportional to symbol periods.
  double get samplesPerSymbol => _samplesPerSymbol;

  /// Exponentially-weighted moving average of recent symbol quality, in
  /// 0.0..1.0. Useful as a "lock indicator" for callers that want to
  /// gate on slicer lock before running expensive frame-parsing logic.
  double get qualityEma => _qualityEma;

  /// Process a buffer of samples. For each symbol-period crossing, emits
  /// a [SlicedSymbol] via [onSymbol].
  ///
  /// Symbols are emitted *during* this call, before it returns; callers
  /// may safely invoke frame-parsing logic from inside [onSymbol].
  void process(
    List<double> samples,
    int start,
    int end,
    void Function(SlicedSymbol) onSymbol,
  ) {
    for (var i = start; i < end; i++) {
      _symbolBuffer.add(samples[i]);
      _phase += 1.0;

      final target = _samplesPerSymbol + _timingNudge;
      if (_phase >= target) {
        _decideAndEmit(onSymbol);
        _phase -= target;
        _timingNudge = 0.0; // applied; recompute next symbol.
      }
    }
  }

  void _decideAndEmit(void Function(SlicedSymbol) onSymbol) {
    final n = _symbolBuffer.length;
    if (n == 0) return;

    // Full-symbol energies for the bit decision.
    _markFilter.reset();
    _spaceFilter.reset();
    _markFilter.feedRange(_symbolBuffer, 0, n);
    _spaceFilter.feedRange(_symbolBuffer, 0, n);

    final markEnergy = _markFilter.magnitudeSquared();
    final spaceEnergy = _spaceFilter.magnitudeSquared();

    final isMark = markEnergy > spaceEnergy;
    final winnerEnergy = isMark ? markEnergy : spaceEnergy;
    final loserEnergy = isMark ? spaceEnergy : markEnergy;

    // Decision quality: (winner - loser) / (winner + loser).
    // 0 = totally ambiguous; 1 = pure tone, no contamination.
    final total = winnerEnergy + loserEnergy;
    final quality = total > 0.0
        ? ((winnerEnergy - loserEnergy) / total).clamp(0.0, 1.0)
        : 0.0;

    _qualityEma = _qualityEmaAlpha * quality +
        (1.0 - _qualityEmaAlpha) * _qualityEma;

    // Timing recovery: re-run the WINNING tone's filter over each half
    // of the symbol buffer. If the second half is stronger, we sampled
    // a bit early — nudge the next boundary later (more samples). If
    // the first half is stronger, we sampled a bit late — nudge it
    // earlier (fewer samples).
    //
    // We only adjust when the absolute energy is well above zero (some
    // tone is present) AND the symbol quality is high enough to trust
    // the direction. At very low SNR the imbalance sign inverts, and
    // we'd thrash the boundary; the quality gate prevents that.
    //
    // The low quality threshold (0.15) is intentional: when emerging
    // from silence into a tone burst, the first few symbols have
    // intermediate quality because each window straddles the
    // silence/tone boundary. We want timing to start converging on
    // those symbols, not wait until quality is fully high.
    if (n >= 4 && quality > 0.15 && winnerEnergy > 1e-6) {
      final half = n ~/ 2;
      final winningFilter = isMark ? _markFilter : _spaceFilter;

      winningFilter.reset();
      winningFilter.feedRange(_symbolBuffer, 0, half);
      final firstHalfEnergy = winningFilter.magnitudeSquared();

      winningFilter.reset();
      winningFilter.feedRange(_symbolBuffer, half, n);
      final secondHalfEnergy = winningFilter.magnitudeSquared();

      // 1e-12 floor avoids div-by-zero on pure silence (which won't
      // reach this branch anyway since quality > 0.15, but defensive).
      final imbalance = (secondHalfEnergy - firstHalfEnergy) /
          (firstHalfEnergy + secondHalfEnergy + 1e-12);

      // Dead-band of ±0.15 prevents constant ±1 jitter at perfect lock.
      if (imbalance > 0.15) {
        _timingNudge = 1.0;
      } else if (imbalance < -0.15) {
        _timingNudge = -1.0;
      }
    }

    _symbolBuffer.clear();

    onSymbol(SlicedSymbol(bit: isMark ? 1 : 0, quality: quality));
  }

  /// Clears all state. Call between bursts or on stream discontinuity.
  void reset() {
    _markFilter.reset();
    _spaceFilter.reset();
    _symbolBuffer.clear();
    _phase = 0.0;
    _timingNudge = 0.0;
    _qualityEma = 0.0;
  }
}

/// One bit-decision output from the slicer.
final class SlicedSymbol {
  /// Constructs a sliced symbol.
  const SlicedSymbol({required this.bit, required this.quality})
      : assert(bit == 0 || bit == 1, 'bit must be 0 or 1'),
        assert(
          quality >= 0.0 && quality <= 1.0,
          'quality must be in [0.0, 1.0]',
        );

  /// The decoded bit value, 0 or 1.
  final int bit;

  /// Decision quality in 0.0..1.0. 1.0 = pure tone; 0.0 = total ambiguity.
  final double quality;
}
