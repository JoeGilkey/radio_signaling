// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:radio_signaling/src/dsp/mdc1200_interleaver.dart';
import 'package:test/test.dart';

void main() {
  group('Mdc1200Interleaver', () {
    test('round-trip preserves data', () {
      // Use a known pattern with all 14 bytes distinct so any
      // mismatch is obvious.
      final bytes = <int>[
        0x01, 0x80, 0xB1, 0x47, // primary data
        0x5A, 0x05, //          // CRC
        0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE, 0x42, 0x69, // redundancy
      ];
      final interleaved = Mdc1200Interleaver.interleave(bytes);
      expect(interleaved.length, equals(112));

      final recovered = Mdc1200Interleaver.deinterleave(interleaved);
      expect(recovered, equals(bytes));
    });

    test('output length is exactly 112 bits', () {
      final bytes = List<int>.filled(14, 0xFF);
      expect(Mdc1200Interleaver.interleave(bytes).length, equals(112));
    });

    test('output length is exactly 14 bytes', () {
      final bits = List<int>.filled(112, 1);
      expect(Mdc1200Interleaver.deinterleave(bits).length, equals(14));
    });

    test('all-zero bytes interleave to all-zero bits', () {
      final bytes = List<int>.filled(14, 0);
      final bits = Mdc1200Interleaver.interleave(bytes);
      expect(bits.every((b) => b == 0), isTrue);
    });

    test('all-ones bytes interleave to all-ones bits', () {
      final bytes = List<int>.filled(14, 0xFF);
      final bits = Mdc1200Interleaver.interleave(bytes);
      expect(bits.every((b) => b == 1), isTrue);
    });

    test('bit pattern is correctly permuted, not just passed through',
        () {
      // bytes[0] = 0x01 — only the LSB is set. After packing LSB-first
      // into logical bits, only logical[0] is set. The interleaver
      // writes logical[lbc] to bits[(j*16)+i] with lbc=i*7+j, so
      // logical[0] (lbc=0, i=0, j=0) goes to bits[(0*16)+0] = bits[0].
      // Everything else is zero.
      final bytes = <int>[0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
      final bits = Mdc1200Interleaver.interleave(bytes);
      expect(bits[0], equals(1));
      for (var i = 1; i < 112; i++) {
        expect(bits[i], equals(0), reason: 'expected bits[$i]=0');
      }

      // bytes[0] = 0x02 — only bit 1 is set. logical[1] = 1,
      // which goes to bits[(1*16)+0] = bits[16].
      final bytes2 = <int>[0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
      final bits2 = Mdc1200Interleaver.interleave(bytes2);
      expect(bits2[16], equals(1));
      // Wait — let me recompute. logical[1] -> lbc=1. lbc=1 means
      // i=0, j=1 (since lbc=i*7+j). So bit position = j*16+i = 1*16+0 = 16. ✓
      for (var i = 0; i < 112; i++) {
        expect(bits2[i], equals(i == 16 ? 1 : 0),
            reason: 'expected bits2[$i]=${i == 16 ? 1 : 0}');
      }
    });

    test('asserts on wrong input size', () {
      expect(() => Mdc1200Interleaver.interleave(<int>[0, 1, 2]),
          throwsA(isA<AssertionError>()));
      expect(() => Mdc1200Interleaver.deinterleave(<int>[0, 1, 2]),
          throwsA(isA<AssertionError>()));
    });
  });
}
