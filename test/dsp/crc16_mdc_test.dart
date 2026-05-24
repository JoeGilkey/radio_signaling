// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:radio_signaling/src/dsp/crc16_mdc.dart';
import 'package:test/test.dart';

void main() {
  group('Mdc1200Crc', () {
    test('matches BatLabs PTT-ID(1234) vector: CRC=0x3E2E', () {
      // From BatLabs reverse-engineering work:
      //   PTT-ID for unit 1234 has primary packet 01 80 12 34 with
      //   CRC bytes 2E 3E transmitted. Read as a little-endian uint16
      //   that's 0x3E2E.
      //
      // This vector confirms the CRC parameters:
      //   poly 0x1021, init 0x0000, refin true, refout true,
      //   xorout 0xFFFF.
      //
      // Reference:
      //   https://batboard.batlabs.com/viewtopic.php?t=36459
      //   (also verified against an independent working production
      //   MDC-1200 decoder)
      final crc = Mdc1200Crc.compute(<int>[0x01, 0x80, 0x12, 0x34]);
      expect(
        crc,
        equals(0x3E2E),
        reason: 'CRC over [01 80 12 34] should be 0x3E2E per BatLabs',
      );
    });

    test('compute over empty bytes returns 0xFFFF (init=0 with xor-out)', () {
      // For init=0 with xor-out=0xFFFF, the CRC of an empty message is
      // the reflected init XOR xor-out = 0 XOR 0xFFFF = 0xFFFF.
      expect(Mdc1200Crc.compute(<int>[]), equals(0xFFFF));
    });

    test('compute is deterministic over the same input', () {
      final input = <int>[0x01, 0x80, 0xB1, 0x47];
      final a = Mdc1200Crc.compute(input);
      final b = Mdc1200Crc.compute(input);
      expect(a, equals(b));
    });

    test('compute distinguishes different inputs', () {
      final a = Mdc1200Crc.compute(<int>[0x01, 0x80, 0xB1, 0x47]);
      final b = Mdc1200Crc.compute(<int>[0x01, 0x80, 0xB1, 0x48]);
      expect(a, isNot(equals(b)));
    });

    test('compute is sensitive to byte order', () {
      final a = Mdc1200Crc.compute(<int>[0x01, 0x80, 0xB1, 0x47]);
      final b = Mdc1200Crc.compute(<int>[0x47, 0xB1, 0x80, 0x01]);
      expect(a, isNot(equals(b)));
    });

    test('verify accepts frame with correct CRC appended', () {
      final data = <int>[0x01, 0x80, 0xB1, 0x47];
      final crc = Mdc1200Crc.compute(data);
      final frame = <int>[
        ...data,
        crc & 0xFF,
        (crc >> 8) & 0xFF,
      ];
      expect(Mdc1200Crc.verify(frame), isTrue);
    });

    test('verify rejects frame with corrupted data', () {
      final data = <int>[0x01, 0x80, 0xB1, 0x47];
      final crc = Mdc1200Crc.compute(data);
      final frame = <int>[
        data[0] ^ 0x01, // corrupt one bit
        data[1],
        data[2],
        data[3],
        crc & 0xFF,
        (crc >> 8) & 0xFF,
      ];
      expect(Mdc1200Crc.verify(frame), isFalse);
    });

    test('verify rejects frame with corrupted CRC', () {
      final data = <int>[0x01, 0x80, 0xB1, 0x47];
      final crc = Mdc1200Crc.compute(data);
      final frame = <int>[
        ...data,
        (crc & 0xFF) ^ 0x01, // corrupt CRC low byte
        (crc >> 8) & 0xFF,
      ];
      expect(Mdc1200Crc.verify(frame), isFalse);
    });

    test('verify rejects single-bit errors anywhere in the frame', () {
      final data = <int>[0x35, 0x89, 0x12, 0x34];
      final crc = Mdc1200Crc.compute(data);
      final frame = <int>[
        ...data,
        crc & 0xFF,
        (crc >> 8) & 0xFF,
      ];
      // Flip each bit one at a time; expect CRC failure each time.
      for (var byteIdx = 0; byteIdx < frame.length; byteIdx++) {
        for (var bitIdx = 0; bitIdx < 8; bitIdx++) {
          final corrupted = List<int>.of(frame);
          corrupted[byteIdx] ^= (1 << bitIdx);
          expect(
            Mdc1200Crc.verify(corrupted),
            isFalse,
            reason: 'single-bit error at byte $byteIdx bit $bitIdx '
                'should fail CRC',
          );
        }
      }
    });
  });
}
