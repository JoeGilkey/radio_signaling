// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// The MDC-1200 16-column × 7-row block (de-)interleaver.
///
/// ## What this is
///
/// MDC-1200 codewords carry 112 bits over the air: 32 bits of actual
/// data (opcode, arg, unit-ID high, unit-ID low) + 16 CRC bits +
/// 64 bits of redundancy from the inner block code. Those 112 bits
/// are **interleaved** before transmission, so that a burst of bit
/// errors on the channel gets spread across multiple code positions
/// instead of clobbering one byte.
///
/// The interleaving is mechanical: a fixed permutation, not a
/// stream cipher or a convolutional code. Once you know the
/// permutation, de-interleaving is a 16-line loop.
///
/// ## The permutation
///
/// Imagine the 112 transmitted bits as a 7-row × 16-column matrix
/// written in row-major order:
///
/// ```
///   row 0:  bits[0]   bits[1]   bits[2]  ... bits[15]
///   row 1:  bits[16]  bits[17]  bits[18] ... bits[31]
///   row 2:  bits[32]  bits[33]  bits[34] ... bits[47]
///   ...
///   row 6:  bits[96]  bits[97]  bits[98] ... bits[111]
/// ```
///
/// The de-interleaver reads it column-by-column instead:
///
/// ```
///   logical[0..6]   = column 0 (bits[0], bits[16], bits[32], ..., bits[96])
///   logical[7..13]  = column 1 (bits[1], bits[17], bits[33], ..., bits[97])
///   ...
///   logical[105..111] = column 15
/// ```
///
/// The resulting 112 logical bits pack LSB-first into 14 bytes:
///
/// - `bytes[0..3]` — primary data (opcode, arg, unit-id high, unit-id low)
/// - `bytes[4..5]` — 16-bit CRC, low byte first
/// - `bytes[6..13]` — convolutional redundancy, ignored in v0.1
///
/// ## Implementation note
///
/// The redundancy bytes (6..13) are not used for error correction in
/// this package — we treat the CRC as the only integrity check. This
/// matches what working production MDC-1200 decoders do in practice;
/// the inner block code can correct single-bit errors but at the cost
/// of substantial complexity (a Viterbi-style decoder), and at clean
/// SNR the CRC is sufficient.
///
/// ## Reference
///
/// Permutation derived from a working production MDC-1200 decoder
/// implementation. No code copied from multimon-ng or any other GPL
/// project.
final class Mdc1200Interleaver {
  Mdc1200Interleaver._();

  /// Bits per codeword.
  static const int codewordBits = 112;

  /// Bytes per codeword after de-interleaving and LSB-first packing.
  static const int codewordBytes = 14;

  /// Useful data bytes per codeword: 4 data + 2 CRC. The remaining
  /// 8 bytes are convolutional redundancy.
  static const int dataBytes = 6;

  /// De-interleave a 112-bit codeword and pack into 14 bytes LSB-first.
  ///
  /// [bits] must have exactly [codewordBits] entries, each 0 or 1.
  /// Returns 14 bytes; bytes 0..5 are the data+CRC payload, bytes
  /// 6..13 are redundancy (caller usually discards).
  static List<int> deinterleave(List<int> bits) {
    assert(bits.length == codewordBits,
        'Expected $codewordBits bits, got ${bits.length}',);

    // Column-by-column readout.
    final logical = List<int>.filled(codewordBits, 0);
    var lbc = 0;
    for (var i = 0; i < 16; i++) {
      for (var j = 0; j < 7; j++) {
        logical[lbc++] = bits[(j * 16) + i] & 1;
      }
    }

    // Pack LSB-first into bytes.
    final bytes = List<int>.filled(codewordBytes, 0);
    for (var i = 0; i < codewordBytes; i++) {
      var b = 0;
      for (var j = 0; j < 8; j++) {
        if (logical[i * 8 + j] != 0) {
          b |= (1 << j);
        }
      }
      bytes[i] = b;
    }
    return bytes;
  }

  /// Inverse of [deinterleave]: given 14 bytes, build the 112-bit
  /// interleaved codeword that would de-interleave back to them.
  ///
  /// Used by the synthesizer to produce on-the-air-shaped bursts.
  /// Bytes 6..13 are typically zero for synthetic test signals (no
  /// real convolutional redundancy); the decoder will discard them.
  static List<int> interleave(List<int> bytes) {
    assert(bytes.length == codewordBytes,
        'Expected $codewordBytes bytes, got ${bytes.length}',);

    // Unpack bytes LSB-first into logical bits.
    final logical = List<int>.filled(codewordBits, 0);
    for (var i = 0; i < codewordBytes; i++) {
      final b = bytes[i];
      for (var j = 0; j < 8; j++) {
        logical[i * 8 + j] = (b >> j) & 1;
      }
    }

    // Invert the column-by-column readout: write to bits[(j*16)+i].
    final bits = List<int>.filled(codewordBits, 0);
    var lbc = 0;
    for (var i = 0; i < 16; i++) {
      for (var j = 0; j < 7; j++) {
        bits[(j * 16) + i] = logical[lbc++];
      }
    }
    return bits;
  }
}
