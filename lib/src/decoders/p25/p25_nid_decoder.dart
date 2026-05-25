// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;
import 'dart:typed_data';

import '../../dsp/bch_63_16.dart';

/// Decodes a P25 Phase 1 Network ID (NID) from the audio surrounding a
/// detected frame sync.
///
/// # Why a learned-channel maximum-likelihood decoder
///
/// Real radio audio from an FM discriminator goes through an audio chain
/// (filters, AGC, possibly compression) that smears each symbol into
/// neighboring sample times — i.e. inter-symbol interference (ISI).
/// Sampling at fixed symbol-center times then quantizing to ±1, ±3 levels
/// (the standard "hard-decision" approach) loses information; BCH(63,16)
/// can correct at most 11 bit errors out of 64, and at typical fireground
/// audio quality the hard-decision symbol-error rate produces 12+ bit
/// errors per NID.
///
/// This decoder instead:
///
/// 1. **Learns a 21-symbol-wide pulse-shape model from preamble+sync.**
///    Since we know the symbol values in the preamble (+3,+3,-3,-3
///    repeating) and the sync (the standard P25 frame-sync pattern),
///    we can set up a least-squares problem: find the linear pulse
///    response `h` such that `audio[n] = sum_k sym[k] * h[n - k*sps]`
///    minimizes residual.
///
/// 2. **For each of the 65,536 valid 16-bit data values**, encodes it
///    via BCH(63,16), maps the 64 bits to 32 4-level symbols, predicts
///    the audio those symbols would produce in the NID region, and
///    measures squared error against the observed audio.
///
/// 3. **Picks the codeword with the lowest error** and reports it along
///    with a confidence indicator (the relative gap between the best
///    codeword's cost and the runner-up's).
///
/// This approach extracts ALL the information the audio carries about
/// the NID, not just the symbol-center samples, and it operates over
/// the constrained codeword space (so the output is BCH-valid by
/// construction). On synth-MP3 audio it produces decodes with a
/// 100-200% relative gap to the runner-up; on adequately-clean real
/// audio it produces decodes with a 10-30% gap.
///
/// # Confidence
///
/// The returned [P25NidDecodeResult.gapPercent] indicates how far below
/// the runner-up the chosen codeword's cost lies, as a percentage. The
/// caller can use it to gate display of the NAC/DUID:
///
/// - `gapPercent > 13%` → high confidence (validated empirically;
///   matches noise level σ ≈ 0.07 in synthetic calibration).
/// - `5% < gapPercent < 13%` → ambiguous; decode is the best guess but
///   may not be correct.
/// - `gapPercent < 5%` → unreliable; audio is below decode threshold.
///
/// [P25NidDecodeResult.nidIntegrityOk] is set to true only when the
/// gap exceeds the high-confidence threshold.
final class P25NidDecoder {
  P25NidDecoder._();

  /// Decode the NID following a detected P25 frame sync.
  ///
  /// [audio] is a window of mono audio samples containing the preamble,
  /// sync, and NID regions. [syncStart] is the index within [audio] of
  /// the FIRST sample of the sync (i.e., the sync occupies
  /// `audio[syncStart .. syncStart + 24 * samplesPerSymbol]`); the NID
  /// occupies the next 32 symbols.
  ///
  /// [samplesPerSymbol] is the audio sample rate divided by 4800 (the
  /// P25 symbol rate); 10 for 48 kHz audio.
  ///
  /// [syncInverted] indicates the polarity of the sync detection. When
  /// true (cross-correlation came out negative), the decoder negates the
  /// audio before processing.
  static P25NidDecodeResult? decode({
    required Float32List audio,
    required int syncStart,
    required int samplesPerSymbol,
    required bool syncInverted,
  }) {
    final sps = samplesPerSymbol;
    const nidLen = 32;
    final syncEnd = syncStart + 24 * sps;
    final nidEnd = syncEnd + nidLen * sps;
    if (nidEnd > audio.length) return null;

    // Apply polarity correction up-front.
    final sign = syncInverted ? -1.0 : 1.0;
    final samples = Float64List(audio.length);
    for (var i = 0; i < audio.length; i++) {
      samples[i] = sign * audio[i];
    }

    // -- Step 1: find pattern_shift via preamble correlation -----------

    // Sync symbol values: derived from the P25 frame sync 0x5575F5FF77FF
    // using the standard dibit→symbol mapping (01→+3, 11→+1, 10→-1,
    // 00→-3).
    const syncSymbols = <int>[
      3, 3, 3, 3, 3, 1, 3, 3, 1, 1, 3, 3, 1, 1, 1, 1,
      3, 1, 3, 1, 1, 1, 1, 1,
    ];

    // Preamble pattern is +3,+3,-3,-3 repeating. The phase relative to
    // sync is unknown ("pattern_shift", 0..3); test all four. Use a
    // single sampling phase of sps/2 at this point — we just need
    // enough to pick the right pattern_shift, not exact alignment.
    const preamblePeriod = <int>[3, 3, -3, -3];
    final maxPreambleSyms = math.min(20, syncStart ~/ sps);
    if (maxPreambleSyms < 8) return null;

    var bestPatternShift = 0;
    var bestPreambleR = -2.0;
    final samplePhase = sps ~/ 2;
    for (var ps = 0; ps < 4; ps++) {
      var sumX = 0.0;
      var sumY = 0.0;
      var sumXY = 0.0;
      var sumX2 = 0.0;
      var sumY2 = 0.0;
      var n = 0;
      for (var k = 1; k <= maxPreambleSyms; k++) {
        final pos = syncStart - k * sps + samplePhase;
        if (pos < 0 || pos >= samples.length) continue;
        final x = preamblePeriod[((ps - k) % 4 + 4) % 4].toDouble();
        final y = samples[pos];
        sumX += x; sumY += y;
        sumXY += x * y;
        sumX2 += x * x; sumY2 += y * y;
        n++;
      }
      if (n < 8) continue;
      final numerator = n * sumXY - sumX * sumY;
      final den = math.sqrt(
            (n * sumX2 - sumX * sumX) * (n * sumY2 - sumY * sumY),
          ) +
          1e-12;
      final r = numerator / den;
      if (r.isFinite && r > bestPreambleR) {
        bestPreambleR = r;
        bestPatternShift = ps;
      }
    }
    if (bestPreambleR < 0.4) return null;

    // Helper to read the "known" symbol at relative position k (preamble
    // when k<0, sync when 0<=k<24, undefined elsewhere).
    int? knownSym(int k) {
      if (k >= 0 && k < 24) return syncSymbols[k];
      if (k < 0) {
        return preamblePeriod[((bestPatternShift + k) % 4 + 4) % 4];
      }
      return null;
    }

    // -- Step 2: learn long-pulse channel from preamble+sync -----------
    //
    // Build a least-squares system H @ h = y_train where:
    //   y_train[i] = audio sample i in training region
    //   H[i, m]    = (sum over symbols k whose pulse position covers
    //                 sample i) sym[k]
    //   h[m]       = the pulse coefficient at offset m from a symbol
    //                center (m ∈ [-L_HALF*sps, +L_HALF*sps])

    const lHalfSyms = 10;
    final pulseLen = (2 * lHalfSyms + 1) * sps;
    const nPreambleTrain = 30;
    final trainFirst = math.max(0, syncStart - nPreambleTrain * sps);
    final trainLast = syncEnd;
    final nTrain = trainLast - trainFirst;
    if (nTrain < pulseLen) return null;

    final h = Float64List(nTrain * pulseLen); // flat H matrix
    final yTrain = Float64List(nTrain);
    for (var si = 0; si < nTrain; si++) {
      yTrain[si] = samples[trainFirst + si];
      final offset = (trainFirst + si) - syncStart;
      final kMin = (offset ~/ sps) - lHalfSyms - 1;
      final kMax = (offset ~/ sps) + lHalfSyms + 1;
      for (var k = kMin; k <= kMax; k++) {
        final mArr = offset - k * sps + lHalfSyms * sps;
        if (mArr >= 0 && mArr < pulseLen) {
          final sv = knownSym(k);
          if (sv != null && sv != 0) {
            h[si * pulseLen + mArr] += sv.toDouble();
          }
        }
      }
    }

    // Solve (H^T H + λI) hLong = H^T y_train via Cholesky.
    final hLong = _solveRegularizedNormalEqns(
      h: h,
      y: yTrain,
      nRows: nTrain,
      nCols: pulseLen,
      lambda: 0.01,
    );
    if (hLong == null) return null;

    // Compute training residual RMS (used as a quality indicator).
    var resSumSq = 0.0;
    for (var si = 0; si < nTrain; si++) {
      var pred = 0.0;
      for (var m = 0; m < pulseLen; m++) {
        pred += h[si * pulseLen + m] * hLong[m];
      }
      final r = yTrain[si] - pred;
      resSumSq += r * r;
    }
    final channelRms = math.sqrt(resSumSq / nTrain);

    // -- Step 3: build analysis region (NID + a bit of context) --------

    final regionFirst = syncEnd - lHalfSyms * sps;
    final regionLast = math.min(samples.length, nidEnd + lHalfSyms * sps);
    final regionN = regionLast - regionFirst;

    final fixedAudio = Float64List(regionN);
    // Contribution from known symbols (preamble + sync) at each sample
    // in the analysis region.
    for (var k = -(nPreambleTrain + 2); k < 26; k++) {
      final sv = knownSym(k);
      if (sv == null || sv == 0) continue;
      final svD = sv.toDouble();
      for (var mArr = 0; mArr < pulseLen; mArr++) {
        final m = mArr - lHalfSyms * sps;
        final sa = syncStart + k * sps + m;
        final sr = sa - regionFirst;
        if (sr >= 0 && sr < regionN) {
          fixedAudio[sr] += svD * hLong[mArr];
        }
      }
    }

    final realRegion = Float64List(regionN);
    for (var i = 0; i < regionN; i++) {
      realRegion[i] = samples[regionFirst + i];
    }
    // rmf = real - fixed
    final rmf = Float64List(regionN);
    var rmfNorm2 = 0.0;
    for (var i = 0; i < regionN; i++) {
      rmf[i] = realRegion[i] - fixedAudio[i];
      rmfNorm2 += rmf[i] * rmf[i];
    }

    // Basis: for each NID symbol k=0..31, its audio contribution per
    // sample (a column of the design matrix for NID).
    final basis = Float64List(nidLen * regionN);
    for (var nidK = 0; nidK < nidLen; nidK++) {
      final k = 24 + nidK;
      for (var mArr = 0; mArr < pulseLen; mArr++) {
        final m = mArr - lHalfSyms * sps;
        final sa = syncStart + k * sps + m;
        final sr = sa - regionFirst;
        if (sr >= 0 && sr < regionN) {
          basis[nidK * regionN + sr] = hLong[mArr];
        }
      }
    }

    // basisDotRmf[k] = sum over region samples of basis[k, s] * rmf[s]
    final basisDotRmf = Float64List(nidLen);
    for (var k = 0; k < nidLen; k++) {
      var s = 0.0;
      final base = k * regionN;
      for (var i = 0; i < regionN; i++) {
        s += basis[base + i] * rmf[i];
      }
      basisDotRmf[k] = s;
    }

    // basisDotBasis[i][j] = sum over region samples of basis[i, s] * basis[j, s]
    final basisDotBasis = Float64List(nidLen * nidLen);
    for (var i = 0; i < nidLen; i++) {
      final baseI = i * regionN;
      for (var j = i; j < nidLen; j++) {
        final baseJ = j * regionN;
        var s = 0.0;
        for (var n = 0; n < regionN; n++) {
          s += basis[baseI + n] * basis[baseJ + n];
        }
        basisDotBasis[i * nidLen + j] = s;
        if (i != j) basisDotBasis[j * nidLen + i] = s;
      }
    }

    // -- Step 4: score all 65,536 BCH codewords ------------------------

    final codebook = _BchCodebook.instance;
    final costs = Float64List(65536);
    final tmpQuad = Float64List(nidLen);
    for (var d16 = 0; d16 < 65536; d16++) {
      final cwBase = d16 * nidLen;
      // Linear term: -2 * sum_k symVec[k] * basisDotRmf[k]
      var linear = 0.0;
      for (var k = 0; k < nidLen; k++) {
        linear += codebook.symVecs[cwBase + k] * basisDotRmf[k];
      }
      // Quadratic term: sum_{i,j} symVec[i] * bdb[i,j] * symVec[j]
      // Compute tmp = symVec @ bdb, then dot with symVec.
      for (var i = 0; i < nidLen; i++) {
        var s = 0.0;
        final rowBase = i * nidLen;
        for (var j = 0; j < nidLen; j++) {
          s += codebook.symVecs[cwBase + j] * basisDotBasis[rowBase + j];
        }
        tmpQuad[i] = s;
      }
      var quad = 0.0;
      for (var i = 0; i < nidLen; i++) {
        quad += codebook.symVecs[cwBase + i] * tmpQuad[i];
      }
      costs[d16] = rmfNorm2 - 2.0 * linear + quad;
    }

    // -- Step 5: find top-1 and gap ------------------------------------
    var top1 = 0;
    var top1Cost = costs[0];
    for (var i = 1; i < 65536; i++) {
      if (costs[i] < top1Cost) {
        top1Cost = costs[i];
        top1 = i;
      }
    }
    var top2Cost = double.infinity;
    for (var i = 0; i < 65536; i++) {
      if (i == top1) continue;
      if (costs[i] < top2Cost) top2Cost = costs[i];
    }

    final gapPercent =
        top1Cost > 0 ? (top2Cost - top1Cost) / top1Cost * 100.0 : 0.0;
    final gapNormPercent =
        rmfNorm2 > 0 ? (top2Cost - top1Cost) / rmfNorm2 * 100.0 : 0.0;

    final nac = (top1 >> 4) & 0xFFF;
    final duid = top1 & 0xF;

    // High-confidence threshold derived from noise calibration: 13%
    // relative gap is the boundary above which decodes are 100% reliable
    // on a synthetic-MP3 noise sweep.
    const integrityGapThreshold = 13.0;
    final integrityOk = gapPercent >= integrityGapThreshold;

    return P25NidDecodeResult(
      nac: nac,
      duid: duid,
      nidIntegrityOk: integrityOk,
      bchErrorsCorrected: 0,
      preambleFitR: bestPreambleR,
      gapPercent: gapPercent,
      gapNormPercent: gapNormPercent,
      channelRms: channelRms,
      patternShift: bestPatternShift,
    );
  }

  /// Solve `(H^T H + λI) x = H^T y` for x, where H is stored in row-major
  /// flat form with [nRows] rows and [nCols] columns. Uses Cholesky
  /// factorization of the symmetric positive-definite normal equations.
  /// Returns null if the matrix is not positive definite (shouldn't
  /// happen with λ > 0 but checked defensively).
  static Float64List? _solveRegularizedNormalEqns({
    required Float64List h,
    required Float64List y,
    required int nRows,
    required int nCols,
    required double lambda,
  }) {
    // Compute A = H^T H + λI (nCols × nCols, symmetric).
    final a = Float64List(nCols * nCols);
    for (var i = 0; i < nCols; i++) {
      for (var j = i; j < nCols; j++) {
        var s = 0.0;
        for (var r = 0; r < nRows; r++) {
          s += h[r * nCols + i] * h[r * nCols + j];
        }
        if (i == j) s += lambda;
        a[i * nCols + j] = s;
        if (i != j) a[j * nCols + i] = s;
      }
    }

    // Compute b = H^T y (length nCols).
    final b = Float64List(nCols);
    for (var i = 0; i < nCols; i++) {
      var s = 0.0;
      for (var r = 0; r < nRows; r++) {
        s += h[r * nCols + i] * y[r];
      }
      b[i] = s;
    }

    // Cholesky decomposition: A = L L^T. L is lower-triangular stored
    // in-place into `a`'s lower triangle.
    final l = Float64List(nCols * nCols);
    for (var i = 0; i < nCols; i++) {
      for (var j = 0; j <= i; j++) {
        var s = a[i * nCols + j];
        for (var k = 0; k < j; k++) {
          s -= l[i * nCols + k] * l[j * nCols + k];
        }
        if (i == j) {
          if (s <= 0) return null;
          l[i * nCols + i] = math.sqrt(s);
        } else {
          l[i * nCols + j] = s / l[j * nCols + j];
        }
      }
    }

    // Forward solve L z = b.
    final z = Float64List(nCols);
    for (var i = 0; i < nCols; i++) {
      var s = b[i];
      for (var k = 0; k < i; k++) {
        s -= l[i * nCols + k] * z[k];
      }
      z[i] = s / l[i * nCols + i];
    }

    // Backward solve L^T x = z.
    final x = Float64List(nCols);
    for (var i = nCols - 1; i >= 0; i--) {
      var s = z[i];
      for (var k = i + 1; k < nCols; k++) {
        s -= l[k * nCols + i] * x[k];
      }
      x[i] = s / l[i * nCols + i];
    }
    return x;
  }
}

/// Cached lookup table of all 65,536 BCH(63,16) codewords expressed as
/// their 32 NID symbol values (4-level ±1, ±3).
///
/// Built lazily on first access. About 8 MB at Float32 precision.
final class _BchCodebook {
  _BchCodebook._(this.symVecs);

  static final _BchCodebook instance = _build();

  /// 65,536 × 32 = 2,097,152 entries. Stored row-major: codeword `d16`
  /// occupies `symVecs[d16*32 .. d16*32 + 32]`.
  final Float32List symVecs;

  static _BchCodebook _build() {
    const n = 65536;
    final symVecs = Float32List(n * 32);
    for (var d16 = 0; d16 < n; d16++) {
      // Compute the 47-bit BCH parity.
      final parity = Bch63_16.encode(d16);

      // Build the full 64-bit codeword MSB-first:
      //   bits[0..15]   = 16 data bits (d16, MSB-first)
      //   bits[16..62]  = 47 parity bits (parity, MSB-first)
      //   bits[63]      = overall-parity bit (XOR of all 63 prior bits).
      //                    Per the P25 NID definition, this bit IS
      //                    transmitted on-air, so we must include it
      //                    so codebook symbol[31] matches received audio.
      final bits = Int8List(64);
      var overall = 0;
      for (var i = 0; i < 16; i++) {
        final b = ((d16 >> (15 - i)) & 1);
        bits[i] = b;
        overall ^= b;
      }
      for (var i = 0; i < 47; i++) {
        final b = ((parity >> (46 - i)) & 1);
        bits[16 + i] = b;
        overall ^= b;
      }
      bits[63] = overall;

      // Pair up consecutive bits (MSB, LSB) into dibits, then map to
      // 4-level symbols per the P25 standard:
      //   00 → -3,  01 → +3,  10 → -1,  11 → +1
      final base = d16 * 32;
      for (var pairIdx = 0; pairIdx < 32; pairIdx++) {
        final dibit = (bits[pairIdx * 2] << 1) | bits[pairIdx * 2 + 1];
        symVecs[base + pairIdx] = switch (dibit) {
          0 => -3.0,
          1 => 3.0,
          2 => -1.0,
          _ => 1.0,
        };
      }
    }
    return _BchCodebook._(symVecs);
  }
}

/// Result of a P25 NID decode attempt.
final class P25NidDecodeResult {
  /// Construct a NID decode result.
  const P25NidDecodeResult({
    required this.nac,
    required this.duid,
    required this.nidIntegrityOk,
    required this.bchErrorsCorrected,
    required this.preambleFitR,
    required this.gapPercent,
    required this.gapNormPercent,
    required this.channelRms,
    required this.patternShift,
  });

  /// Extracted 12-bit Network Access Code. Always populated when the
  /// decoder produces a result; trustworthiness is indicated by
  /// [nidIntegrityOk].
  final int? nac;

  /// Extracted 4-bit Data Unit ID. Always populated when the decoder
  /// produces a result.
  final int? duid;

  /// Whether the decoder's confidence gap exceeds the high-confidence
  /// threshold (13% relative gap to the runner-up codeword). When true,
  /// the decode has been validated empirically to be reliable; when
  /// false, NAC/DUID are best-guesses and may not be correct.
  final bool nidIntegrityOk;

  /// Always 0 for the ML decoder (which doesn't perform iterative bit
  /// correction; instead it searches the full BCH codeword space).
  /// Retained for compatibility with the [TpsBurstEvent] schema.
  final int bchErrorsCorrected;

  /// Pearson correlation of preamble symbols vs sampled audio. Always
  /// at least 0.4 for any returned result; values above 0.9 indicate
  /// clean audio.
  final double preambleFitR;

  /// Relative gap (in %) between the top codeword's cost and the
  /// runner-up's cost, normalized by the top cost. Larger = more
  /// confident.
  final double gapPercent;

  /// Gap normalized by the signal energy in the analysis region. Less
  /// sensitive to overall scale than [gapPercent] but otherwise similar.
  final double gapNormPercent;

  /// RMS of the channel-fit residual on the preamble+sync training
  /// region. Lower = better channel model = cleaner audio.
  final double channelRms;

  /// The preamble pattern-shift (0..3) chosen by the preamble fit. The
  /// preamble is +3,+3,-3,-3 repeating; pattern_shift identifies where
  /// in the period the last preamble symbol falls.
  final int patternShift;

  /// Convenience: whether the decoder considers the result high-quality
  /// enough to expose to the user. Alias for [nidIntegrityOk].
  bool get strongIntegrity => nidIntegrityOk;
}
