// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// Sliding bit-level correlator that detects a fixed sync word in an
/// incoming bit stream, tolerating a small number of bit errors.
///
/// ## How it works
///
/// The detector maintains a rolling N-bit window (where N is the sync
/// word length) and pushes each incoming bit through it. On every bit,
/// it XORs the window against the target pattern and counts the
/// population (number of mismatched bits). If the count is at or below
/// the tolerance threshold, a match is reported.
///
/// ## Why a sliding correlator
///
/// MDC-1200 (and similar protocols) frame-align by transmitting a
/// well-known sync pattern after a preamble. The decoder doesn't know
/// where bit 0 of the codeword starts relative to the symbol stream
/// because the preamble length varies and the slicer's first locked
/// symbol may be anywhere within the preamble. A sliding correlator
/// finds the alignment without needing to know it in advance.
///
/// ## False-sync tolerance
///
/// A higher [tolerance] catches more real frames at the cost of more
/// false syncs in random bit patterns. For an N-bit sync word, the
/// probability of a false sync per bit (assuming a uniform random
/// stream) is approximately C(N,0)+C(N,1)+...+C(N,t) over 2^N. For
/// N=40 and t=2, that's about (1+40+780)/2^40 ≈ 7.5e-10 per bit, or
/// about one false sync per ~40 minutes of continuous random audio at
/// 1200 baud. In practice the bit stream is not random — voice and
/// silence produce highly biased patterns — so real-world false-sync
/// rates differ. Tune in the field.
final class SyncWordDetector {
  /// Creates a detector for [pattern] (low N bits used) with N =
  /// [patternBits], tolerating up to [tolerance] bit mismatches.
  SyncWordDetector({
    required int pattern,
    required this.patternBits,
    this.tolerance = 2,
  })  : _mask = patternBits == 64 ? -1 : (1 << patternBits) - 1,
        _pattern = pattern & (patternBits == 64 ? -1 : (1 << patternBits) - 1) {
    assert(patternBits >= 1 && patternBits <= 64,
        'patternBits must be in 1..64',);
    assert(tolerance >= 0 && tolerance <= patternBits,
        'tolerance must be in 0..patternBits',);
  }

  /// Number of bits in the sync pattern.
  final int patternBits;

  /// Maximum number of bit mismatches still considered a match.
  final int tolerance;

  final int _pattern;
  final int _mask;

  // The rolling window. We use int (64-bit on dart2native, may be
  // truncated to 53-bit on web — fine because patternBits <= 64 and
  // we mask after each shift).
  int _window = 0;

  // Total bits consumed since reset, used for diagnostics.
  int _bitsConsumed = 0;

  /// Bits seen since the last [reset].
  int get bitsConsumed => _bitsConsumed;

  /// Push one bit. Returns a [SyncMatch] if the window now matches the
  /// pattern within [tolerance], otherwise null.
  ///
  /// The reported [SyncMatch.matchedAtBit] is the index (counted from
  /// reset, 1-based) of the bit that completed the match — i.e., the
  /// last bit of the sync word. The frame payload starts on the next
  /// bit.
  SyncMatch? feed(int bit) {
    _window = ((_window << 1) | (bit & 1)) & _mask;
    _bitsConsumed++;
    if (_bitsConsumed < patternBits) return null;

    final diff = _window ^ _pattern;
    final mismatches = _popcount(diff);
    if (mismatches <= tolerance) {
      return SyncMatch(
        matchedAtBit: _bitsConsumed,
        bitErrors: mismatches,
      );
    }
    return null;
  }

  /// Clears all state.
  void reset() {
    _window = 0;
    _bitsConsumed = 0;
  }

  // Hamming weight via Brian Kernighan's bit-clear trick. We avoid
  // popcount intrinsics because Dart doesn't expose them portably; for
  // 40-bit values this loops 0..40 times and is plenty fast.
  static int _popcount(int x) {
    var n = x;
    var count = 0;
    while (n != 0) {
      n &= n - 1;
      count++;
    }
    return count;
  }
}

/// Result of a successful sync-word match.
final class SyncMatch {
  /// Constructs a sync match.
  const SyncMatch({required this.matchedAtBit, required this.bitErrors});

  /// 1-based bit index where the match completed (last bit of sync).
  /// Frame payload starts at bit `matchedAtBit + 1`.
  final int matchedAtBit;

  /// Number of bit positions where the window differed from the
  /// pattern. Always `<= tolerance`.
  final int bitErrors;
}
