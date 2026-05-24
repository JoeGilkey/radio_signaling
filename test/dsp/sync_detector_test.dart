// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:radio_signaling/src/dsp/sync_detector.dart';
import 'package:test/test.dart';

/// Feed bits from [pattern] (MSB-first within [width] bits) into [detector],
/// returning all matches.
List<SyncMatch> _feedPattern(SyncWordDetector detector, int pattern, int width) {
  final matches = <SyncMatch>[];
  for (var i = width - 1; i >= 0; i--) {
    final m = detector.feed((pattern >> i) & 1);
    if (m != null) matches.add(m);
  }
  return matches;
}

void main() {
  group('SyncWordDetector', () {
    test('matches exact pattern at exact tolerance 0', () {
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 0,
      );
      final matches = _feedPattern(det, 0x07092a446f, 40);
      expect(matches.length, equals(1));
      expect(matches[0].bitErrors, equals(0));
      expect(matches[0].matchedAtBit, equals(40));
    });

    test('does not match before full pattern is consumed', () {
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 0,
      );
      // Feed only 39 of the 40 bits.
      for (var i = 39; i > 0; i--) {
        expect(det.feed((0x07092a446f >> i) & 1), isNull);
      }
    });

    test('matches with single bit error if tolerance >= 1', () {
      // Flip the LSB.
      const corrupted = 0x07092a446f ^ 0x01;
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 1,
      );
      final matches = _feedPattern(det, corrupted, 40);
      expect(matches.length, equals(1));
      expect(matches[0].bitErrors, equals(1));
    });

    test('rejects single bit error if tolerance is 0', () {
      const corrupted = 0x07092a446f ^ 0x01;
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 0,
      );
      final matches = _feedPattern(det, corrupted, 40);
      expect(matches, isEmpty);
    });

    test('finds pattern embedded in longer bit stream', () {
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 0,
      );
      // Prepend some garbage bits, then the pattern, then more garbage.
      final matches = <SyncMatch>[];
      void feed(int bit) {
        final m = det.feed(bit);
        if (m != null) matches.add(m);
      }

      // 13 garbage bits.
      for (var i = 0; i < 13; i++) {
        feed(i % 2);
      }
      // Then the real pattern.
      for (var i = 39; i >= 0; i--) {
        feed((0x07092a446f >> i) & 1);
      }
      // Then more garbage that won't re-match.
      for (var i = 0; i < 20; i++) {
        feed(0);
      }

      expect(matches.length, equals(1));
      expect(matches[0].matchedAtBit, equals(13 + 40));
    });

    test('reset clears state', () {
      final det = SyncWordDetector(
        pattern: 0x07092a446f,
        patternBits: 40,
        tolerance: 0,
      );
      _feedPattern(det, 0x07092a446f, 40);
      expect(det.bitsConsumed, equals(40));

      det.reset();
      expect(det.bitsConsumed, equals(0));

      // Should be able to match again.
      final matches = _feedPattern(det, 0x07092a446f, 40);
      expect(matches.length, equals(1));
    });
  });
}
