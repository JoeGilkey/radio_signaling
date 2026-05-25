// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// Binary BCH(63, 16, t=11) code used by P25 to protect the NID
/// (Network ID) field.
///
/// ## What this is
///
/// The P25 NID is a 64-bit field that follows the 48-bit frame sync
/// in every P25 data unit. It carries the 12-bit NAC (Network Access
/// Code, analogous to CTCSS on analog) and the 4-bit DUID (Data Unit
/// ID, identifying frame type). Those 16 bits are protected by a
/// BCH(63, 16) code with an appended overall parity bit:
///
/// ```
///   NID layout (64 bits, MSB-first):
///     [16 bits data: NAC(12) | DUID(4)]
///     [47 bits BCH parity]
///     [1 bit overall parity]
/// ```
///
/// The BCH(63, 16) code over GF(2⁶) corrects up to 11 bit errors and
/// has minimum distance ≥ 23. The generator polynomial is the
/// product of the minimal polynomials of α¹, α³, α⁵, α⁷, α⁹, α¹¹,
/// α¹³, α¹⁵, α²¹ in GF(64) constructed from the primitive polynomial
/// p(x) = x⁶ + x + 1.
///
/// ## Implementation: streaming LFSR
///
/// Encoding and syndrome computation use a linear feedback shift
/// register holding the running 47-bit remainder. Bits are fed in
/// one at a time MSB-first; the LFSR XORs the (truncated) generator
/// polynomial when feedback is 1. The register state is always
/// ≤ 47 bits, which fits comfortably in JS doubles' 53-bit integer
/// precision, so this code is web-safe.
///
/// ## What this implementation provides
///
/// - [encode] for systematic encoding of test vectors.
/// - [computeSyndromeFromBits] for the streaming integrity check.
/// - [extractDataFromBits] for pulling the 16-bit data field from a
///   NID, with no error correction.
/// - [decodeCodeword] for full Berlekamp-Massey decoding with
///   Chien search, correcting up to 11 errors in 63 bits.
///
/// ## Reference
///
/// Generator polynomial derived from first principles per the
/// minimal-polynomial construction described in Wicker, "Error
/// Control Systems for Digital Communication and Storage" (1995),
/// chapter 5. Verified by computer-algebra reproduction. No code
/// copied from any GPL implementation.
// The name mirrors the mathematical BCH(63,16) notation; the
// embedded digits aren't strict UpperCamelCase, so we silence the
// lint here.
// ignore: camel_case_types
final class Bch63_16 {
  Bch63_16._();

  /// Generator polynomial coefficients, with bit `i` = coefficient
  /// of `xⁱ`. Degree 47 (so this is a 48-bit value).
  ///
  /// This is the product of the GF(64) minimal polynomials of
  /// α¹, α³, α⁵, α⁷, α⁹, α¹¹, α¹³, α¹⁵, α²¹ — 9 distinct cyclotomic
  /// cosets summing to 47 parity bits.
  static const int generator = 0xCD930BDD3B2B;

  /// Lower 47 bits of the generator polynomial — what gets XOR'd
  /// into the LFSR register when feedback is 1.
  static const int _generatorLow47 = 0x4D930BDD3B2B;

  /// Codeword length in bits (n).
  static const int codewordBits = 63;

  /// Information length in bits (k).
  static const int dataBits = 16;

  /// Parity length in bits (n - k).
  static const int parityBits = 47;

  /// Mask for the 47-bit LFSR register.
  static const int _registerMask = 0x7FFFFFFFFFFF; // 47 ones

  /// Encode 16 data bits into a 47-bit BCH parity field.
  ///
  /// The complete 63-bit systematic codeword is `[data:16][parity:47]`
  /// with `data` in the high 16 bits. Returned here is just the
  /// parity, which the caller assembles into the codeword by
  /// shifting and OR-ing.
  static int encode(int data) {
    assert(data >= 0 && data <= 0xFFFF,
        'data must be a 16-bit unsigned value',);

    var reg = 0;
    for (var i = dataBits - 1; i >= 0; i--) {
      final bit = (data >> i) & 1;
      final feedback = bit ^ ((reg >> (parityBits - 1)) & 1);
      reg = (reg << 1) & _registerMask;
      if (feedback != 0) {
        reg ^= _generatorLow47;
      }
    }
    return reg;
  }

  /// Compute the BCH syndrome by streaming codeword bits one at a
  /// time MSB-first through the LFSR.
  ///
  /// Returns 0 iff the codeword is a valid BCH(63,16) codeword
  /// (i.e. divisible by the generator polynomial). Nonzero means
  /// the codeword has errors; full Berlekamp-Massey decoding could
  /// potentially recover the original data up to 11 errors, but
  /// v0.2.0 Phase 1 doesn't implement that.
  ///
  /// [bits] should be 63 bits, but the function accepts any length
  /// and just returns the running register state.
  static int computeSyndromeFromBits(Iterable<int> bits) {
    var reg = 0;
    for (final bit in bits) {
      final feedback = (bit & 1) ^ ((reg >> (parityBits - 1)) & 1);
      reg = (reg << 1) & _registerMask;
      if (feedback != 0) {
        reg ^= _generatorLow47;
      }
    }
    return reg;
  }

  /// Extract the 16-bit data field from the high 16 bits of a 63-bit
  /// codeword represented as a sequence of bits MSB-first.
  ///
  /// Does not verify integrity — combine with [computeSyndromeFromBits]
  /// for that. Assumes [bits] has at least 16 entries.
  static int extractDataFromBits(List<int> bits) {
    assert(bits.length >= 16, 'need at least 16 bits to extract data');
    var data = 0;
    for (var i = 0; i < 16; i++) {
      data = (data << 1) | (bits[i] & 1);
    }
    return data;
  }

  /// Maximum number of bit errors this code can correct (t = 11).
  static const int maxCorrectableErrors = 11;

  // ============================================================
  // Full Berlekamp-Massey decoder
  // ============================================================
  //
  // The BCH(63,16) code is defined over GF(2⁶) = GF(64). For full
  // decoding we work with elements of GF(64), so we precompute log
  // and exp tables using the primitive polynomial p(x) = x⁶ + x + 1
  // (numeric value 0x43).
  //
  // Algorithm outline:
  //   1. Compute syndromes S_i = r(α^i) for i=1..2t (i.e. i=1..22).
  //   2. If all syndromes are zero, return the codeword unchanged.
  //   3. Run Berlekamp-Massey iteration on the syndrome sequence to
  //      obtain the error-locator polynomial Λ(x).
  //   4. Chien search: find roots of Λ(x) by evaluating it at α^(-i)
  //      for i=0..62; a root at α^(-i) indicates an error at bit
  //      position i (counted from the LSB end).
  //   5. Flip the indicated bits.
  //   6. Recompute syndromes; if zero, decoding succeeded.
  //
  // We use GF(64) tables and operate on bits[] as a 63-element MSB-first
  // list (bits[0] is the highest power, bits[62] is the LSB).

  /// Size of the GF(2⁶) field, i.e. 64.
  static const int _gfSize = 64;

  /// Primitive polynomial: x⁶ + x + 1, in binary 1000011 = 0x43.
  static const int _gfPrimitive = 0x43;

  /// Lazily-initialized GF(64) exponent table: [_gfExp[i]] = α^i.
  static final List<int> _gfExp = _buildExpTable();

  /// Lazily-initialized GF(64) log table: [_gfLog[x]] = i such that α^i = x.
  static final List<int> _gfLog = _buildLogTable();

  static List<int> _buildExpTable() {
    final exp = List<int>.filled(_gfSize, 0);
    var x = 1;
    for (var i = 0; i < _gfSize - 1; i++) {
      exp[i] = x;
      x <<= 1;
      if ((x & _gfSize) != 0) {
        x ^= _gfPrimitive;
      }
    }
    exp[_gfSize - 1] = exp[0]; // α^63 == α^0 == 1 (closing the cycle)
    return exp;
  }

  static List<int> _buildLogTable() {
    final exp = _gfExp;
    final log = List<int>.filled(_gfSize, 0);
    for (var i = 0; i < _gfSize - 1; i++) {
      log[exp[i]] = i;
    }
    return log;
  }

  /// GF(64) multiplication.
  static int _gfMul(int a, int b) {
    if (a == 0 || b == 0) return 0;
    return _gfExp[(_gfLog[a] + _gfLog[b]) % 63];
  }

  /// GF(64) inverse.
  static int _gfInv(int a) {
    assert(a != 0, 'cannot invert zero in GF(64)');
    return _gfExp[(63 - _gfLog[a]) % 63];
  }

  /// Compute the 22 BCH syndromes S_i = r(α^i) for i=1..22.
  ///
  /// Returns a length-22 list of GF(64) elements. [bits] should be
  /// 63 bits MSB-first; bits[0] is the highest power of x.
  static List<int> _bchSyndromes(List<int> bits) {
    final syndromes = List<int>.filled(22, 0);
    for (var i = 1; i <= 22; i++) {
      var s = 0;
      for (var j = 0; j < 63; j++) {
        if (bits[j] != 0) {
          // bit j corresponds to x^(62-j); evaluate at α^i:
          // (α^i)^(62 - j) = α^(i*(62-j))
          final power = (i * (62 - j)) % 63;
          s ^= _gfExp[power];
        }
      }
      syndromes[i - 1] = s;
    }
    return syndromes;
  }

  /// Berlekamp-Massey algorithm — find the shortest LFSR that produces
  /// the syndrome sequence. Returns the error-locator polynomial as a
  /// list of GF(64) coefficients [Λ_0, Λ_1, ..., Λ_L] where Λ_0 = 1,
  /// or null if more than [t] errors are detected (uncorrectable).
  static List<int>? _berlekampMassey(List<int> syndromes, int t) {
    final nSynd = 2 * t;
    // Current locator polynomial (starts as L = 1, coefficients [1]).
    var L = <int>[1];
    // Previous locator (before last correction).
    var B = <int>[1];
    // Iteration count without correction (controls x^shift in B).
    var xPow = 1;
    // Length of current LFSR.
    var lLen = 0;

    for (var k = 0; k < nSynd; k++) {
      // Compute discrepancy delta = S_k + sum_{i=1..L.length-1} L[i] * S_{k-i}
      var delta = syndromes[k];
      for (var i = 1; i < L.length; i++) {
        if (i <= k) {
          delta ^= _gfMul(L[i], syndromes[k - i]);
        }
      }

      if (delta == 0) {
        // No correction needed this step; just bump shift.
        xPow++;
      } else if (2 * lLen <= k) {
        // Length update: new L = L - (delta) * x^xPow * B
        final newL = List<int>.from(L);
        final targetLen = (newL.length > B.length + xPow)
            ? newL.length
            : B.length + xPow;
        while (newL.length < targetLen) {
          newL.add(0);
        }
        for (var i = 0; i < B.length; i++) {
          newL[i + xPow] ^= _gfMul(delta, B[i]);
        }
        // Update B = L / delta (scale previous L by 1/delta).
        final invDelta = _gfInv(delta);
        final newB = <int>[];
        for (final c in L) {
          newB.add(_gfMul(c, invDelta));
        }
        B = newB;
        L = newL;
        lLen = k + 1 - lLen;
        xPow = 1;
      } else {
        // No length update; just adjust L by (delta) * x^xPow * B.
        final newL = List<int>.from(L);
        final targetLen = (newL.length > B.length + xPow)
            ? newL.length
            : B.length + xPow;
        while (newL.length < targetLen) {
          newL.add(0);
        }
        for (var i = 0; i < B.length; i++) {
          newL[i + xPow] ^= _gfMul(delta, B[i]);
        }
        L = newL;
        xPow++;
      }
    }

    // Trim trailing zeros.
    while (L.length > 1 && L[L.length - 1] == 0) {
      L.removeLast();
    }

    final nErrors = L.length - 1;
    if (nErrors > t) {
      return null;
    }
    return L;
  }

  /// Chien search: find all roots of [locator] in GF(64) and return
  /// the corresponding error bit positions (0 = LSB end of codeword,
  /// 62 = MSB end). A root at α^(-i) means bit position i has an error.
  static List<int> _chienSearch(List<int> locator) {
    final positions = <int>[];
    for (var i = 0; i < 63; i++) {
      // Evaluate locator at α^(-i) = α^(63-i).
      var val = 0;
      for (var j = 0; j < locator.length; j++) {
        if (locator[j] != 0) {
          final power = (j * (63 - i)) % 63;
          val ^= _gfMul(locator[j], _gfExp[power]);
        }
      }
      if (val == 0) {
        positions.add(i);
      }
    }
    return positions;
  }

  /// Full Berlekamp-Massey decoder for BCH(63,16,t=11).
  ///
  /// Input: 63 bits MSB-first (bits[0] = highest power of x, bits[62] = LSB).
  /// Output: corrected 63-bit codeword as a `List<int>`, plus the number of
  /// errors corrected, or null if the received word is more than 11 errors
  /// from any valid codeword.
  ///
  /// Use [extractDataFromBits] on the returned codeword to get the 16-bit
  /// NAC+DUID data field.
  static BchDecodeResult? decodeCodeword(List<int> bits) {
    assert(bits.length == 63, 'BCH codeword must be exactly 63 bits');

    final syndromes = _bchSyndromes(bits);
    if (syndromes.every((s) => s == 0)) {
      return BchDecodeResult(corrected: List<int>.from(bits), errors: 0);
    }

    final locator = _berlekampMassey(syndromes, maxCorrectableErrors);
    if (locator == null) {
      return null;
    }

    final nErrors = locator.length - 1;
    final positions = _chienSearch(locator);
    if (positions.length != nErrors) {
      // Inconsistency; locator polynomial didn't yield the expected
      // number of roots. Decoder failure.
      return null;
    }

    // Flip indicated bits. Position i is from LSB (bit at codeword
    // index 62 - i).
    final corrected = List<int>.from(bits);
    for (final pos in positions) {
      final idx = 62 - pos;
      if (idx < 0 || idx >= 63) {
        return null; // sanity check
      }
      corrected[idx] ^= 1;
    }

    // Verify by recomputing syndromes.
    final verify = _bchSyndromes(corrected);
    if (verify.any((s) => s != 0)) {
      return null;
    }

    return BchDecodeResult(corrected: corrected, errors: nErrors);
  }
}

/// Result of a successful BCH(63,16) decode.
final class BchDecodeResult {
  /// Construct a decode result.
  const BchDecodeResult({required this.corrected, required this.errors});

  /// The corrected 63-bit codeword, MSB-first (bit 62 first).
  final List<int> corrected;

  /// Number of errors that were corrected (0 to 11 inclusive).
  final int errors;
}
