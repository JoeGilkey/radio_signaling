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
/// ## What this implementation provides (v0.2 Phase 1 scope)
///
/// - [encode] for systematic encoding of test vectors.
/// - [computeSyndromeFromBits] for the streaming integrity check.
/// - [extractDataFromBits] for pulling the 16-bit data field from a
///   NID, with no error correction.
///
/// Full error correction (Berlekamp-Massey + Chien search) is **not**
/// implemented in v0.2 Phase 1. For TPS detection we only need to
/// know whether the NID is valid as received; if it's not, the
/// detector reports a burst with an unverified DUID. Phase 2 will
/// add full BCH correction for the full decoder.
///
/// ## Reference
///
/// Generator polynomial derived from first principles per the
/// minimal-polynomial construction described in Wicker, "Error
/// Control Systems for Digital Communication and Storage" (1995),
/// chapter 5. Verified by computer-algebra reproduction. No code
/// copied from any GPL implementation.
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
}
