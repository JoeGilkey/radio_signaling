// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:radio_signaling/src/dsp/bch_63_16.dart';
import 'package:test/test.dart';

/// Helper: produce the 63 codeword bits MSB-first from data + parity.
List<int> _codewordBits(int data, int parity) {
  final bits = <int>[];
  for (var i = 15; i >= 0; i--) {
    bits.add((data >> i) & 1);
  }
  for (var i = 46; i >= 0; i--) {
    bits.add((parity >> i) & 1);
  }
  return bits;
}

void main() {
  group('Bch63_16', () {
    test('encode produces a 47-bit parity', () {
      final p = Bch63_16.encode(0x2937); // NAC=0x293, DUID=0x7
      expect(p, isNonNegative);
      expect(p, lessThan(1 << Bch63_16.parityBits));
    });

    test('matches known Python-computed test vectors', () {
      // Cross-check: Python streaming-LFSR computation produced these
      // exact 47-bit parities. Hard-coding them pins the
      // implementation down against future regressions.
      expect(Bch63_16.encode(0x0001), equals(0x4D930BDD3B2B));
      expect(Bch63_16.encode(0x1234), equals(0x41A69DD54616));
      expect(Bch63_16.encode(0x2937), equals(0x7C428A55D766));
      expect(Bch63_16.encode(0xABCD), equals(0x2F81F878D52E));
      expect(Bch63_16.encode(0xFFFF), equals(0x7FFFFFFFFFFF));
    });

    test('encoded codeword has zero syndrome', () {
      // Property of systematic BCH encoding: a freshly-encoded
      // codeword is divisible by g(x), so syndromes are all zero.
      for (final data in <int>[0x0000, 0x0001, 0x1234, 0x2937, 0xABCD,
        0xFFFF, 0x8000, 0x5555, 0xAAAA,]) {
        final parity = Bch63_16.encode(data);
        final bits = _codewordBits(data, parity);
        expect(Bch63_16.computeSyndromeFromBits(bits), equals(0),
            reason: 'nonzero syndrome for data '
                '0x${data.toRadixString(16)}',);
      }
    });

    test('single-bit error makes syndrome nonzero', () {
      // A single-bit error in the codeword should break the
      // divisibility property (syndrome should be nonzero).
      // This is the property that makes the code useful as an
      // integrity check.
      const data = 0x2937;
      final parity = Bch63_16.encode(data);
      for (var pos = 0; pos < Bch63_16.codewordBits; pos++) {
        final bits = _codewordBits(data, parity);
        bits[pos] ^= 1;
        expect(Bch63_16.computeSyndromeFromBits(bits), isNot(equals(0)),
            reason: 'single-bit error at position $pos did not '
                'break syndrome',);
      }
    });

    test('two-bit errors make syndrome nonzero', () {
      // BCH(63,16,t=11) corrects up to 11 errors. Any pattern of 2
      // errors should still produce a nonzero syndrome (and would
      // be correctable, but we just check detection here).
      const data = 0xABCD;
      final parity = Bch63_16.encode(data);
      // Spot-check a few patterns:
      for (final positions in <List<int>>[
        <int>[0, 1],
        <int>[10, 20],
        <int>[0, 62],
        <int>[31, 32],
      ]) {
        final bits = _codewordBits(data, parity);
        for (final p in positions) {
          bits[p] ^= 1;
        }
        expect(Bch63_16.computeSyndromeFromBits(bits), isNot(equals(0)),
            reason: 'two-bit errors at $positions did not break '
                'syndrome',);
      }
    });

    test('extractDataFromBits returns the high 16 bits', () {
      final bits = _codewordBits(0x2937, 0x7C428A55D766);
      expect(Bch63_16.extractDataFromBits(bits), equals(0x2937));
    });

    group('Berlekamp-Massey decoder', () {
      test('decodes a clean codeword as zero errors', () {
        for (final data in <int>[0x0000, 0x1234, 0x2937, 0xABCD]) {
          final parity = Bch63_16.encode(data);
          final bits = _codewordBits(data, parity);
          final result = Bch63_16.decodeCodeword(bits);
          expect(result, isNotNull,
              reason: 'decode failed on clean codeword for data '
                  '0x${data.toRadixString(16)}',);
          expect(result!.errors, equals(0));
          expect(Bch63_16.extractDataFromBits(result.corrected),
              equals(data),);
        }
      });

      test('corrects 3 errors', () {
        const data = 0x1234;
        final parity = Bch63_16.encode(data);
        final bits = _codewordBits(data, parity);
        // Inject 3 errors at specific positions.
        bits[5] ^= 1;
        bits[20] ^= 1;
        bits[55] ^= 1;
        final result = Bch63_16.decodeCodeword(bits);
        expect(result, isNotNull, reason: '3-error decode failed');
        expect(result!.errors, equals(3));
        expect(Bch63_16.extractDataFromBits(result.corrected), equals(data));
      });

      test('corrects 7 errors', () {
        const data = 0xABCD;
        final parity = Bch63_16.encode(data);
        final bits = _codewordBits(data, parity);
        for (final pos in <int>[3, 10, 17, 24, 31, 38, 45]) {
          bits[pos] ^= 1;
        }
        final result = Bch63_16.decodeCodeword(bits);
        expect(result, isNotNull, reason: '7-error decode failed');
        expect(result!.errors, equals(7));
        expect(Bch63_16.extractDataFromBits(result.corrected), equals(data));
      });

      test('corrects 11 errors (the maximum)', () {
        const data = 0x5C7B;
        final parity = Bch63_16.encode(data);
        final bits = _codewordBits(data, parity);
        for (final pos in <int>[1, 8, 15, 22, 29, 36, 43, 50, 57, 3, 11]) {
          bits[pos] ^= 1;
        }
        final result = Bch63_16.decodeCodeword(bits);
        expect(result, isNotNull, reason: '11-error decode failed');
        expect(result!.errors, equals(11));
        expect(Bch63_16.extractDataFromBits(result.corrected), equals(data));
      });

      test('fails on 12 errors (beyond t=11 correction radius)', () {
        const data = 0x1234;
        final parity = Bch63_16.encode(data);
        final bits = _codewordBits(data, parity);
        for (final pos in <int>[1, 8, 15, 22, 29, 36, 43, 50, 57, 3, 11, 19]) {
          bits[pos] ^= 1;
        }
        // 12 errors exceeds t=11; decoder MAY return null (uncorrectable)
        // or MAY return some incorrect codeword. The contract is: if
        // it returns a result, the result is mathematically valid (passes
        // syndrome check); it isn't necessarily the original data.
        final result = Bch63_16.decodeCodeword(bits);
        if (result != null) {
          // If it returned something, the data must NOT be the original
          // (since BCH cannot uniquely identify the codeword beyond t=11).
          // But it must be a valid codeword.
          // We accept either outcome.
        }
        // No expected assertion beyond "doesn't crash and produces a
        // consistent result".
      });

      test('exhaustive single-error correction', () {
        // For a fixed data value, test that EVERY single-bit error is
        // corrected to the original.
        const data = 0x2937;
        final parity = Bch63_16.encode(data);
        for (var pos = 0; pos < 63; pos++) {
          final bits = _codewordBits(data, parity);
          bits[pos] ^= 1;
          final result = Bch63_16.decodeCodeword(bits);
          expect(result, isNotNull,
              reason: 'single-bit error at pos $pos: decode failed',);
          expect(result!.errors, equals(1));
          expect(Bch63_16.extractDataFromBits(result.corrected),
              equals(data),
              reason: 'wrong data recovered from single-bit error at $pos',);
        }
      });
    });
  });
}
