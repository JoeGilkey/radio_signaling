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
        0xFFFF, 0x8000, 0x5555, 0xAAAA]) {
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
  });
}
