// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;

import 'package:radio_signaling/src/dsp/goertzel.dart';
import 'package:test/test.dart';

/// Generate a sine wave of [frequency] Hz at [sampleRate] for [numSamples].
List<double> _sine(
  double frequency,
  int sampleRate,
  int numSamples, {
  double amplitude = 1.0,
}) {
  final out = List<double>.filled(numSamples, 0.0);
  final dPhase = 2.0 * math.pi * frequency / sampleRate;
  for (var i = 0; i < numSamples; i++) {
    out[i] = amplitude * math.sin(i * dPhase);
  }
  return out;
}

void main() {
  group('GoertzelFilter', () {
    test('detects target frequency with high energy', () {
      const sampleRate = 22050;
      const target = 1200.0;
      final samples = _sine(target, sampleRate, 220);

      final g = GoertzelFilter(
        targetFrequency: target,
        sampleRate: sampleRate,
      );
      g.feedRange(samples, 0, samples.length);
      expect(g.magnitudeSquared(), greaterThan(1000.0));
    });

    test('rejects off-target frequency', () {
      const sampleRate = 22050;
      final samples = _sine(1200.0, sampleRate, 220);

      // Probe for 1800 Hz; should be much lower than 1200 Hz reading.
      final g1200 = GoertzelFilter(
        targetFrequency: 1200.0,
        sampleRate: sampleRate,
      );
      final g1800 = GoertzelFilter(
        targetFrequency: 1800.0,
        sampleRate: sampleRate,
      );
      g1200.feedRange(samples, 0, samples.length);
      g1800.feedRange(samples, 0, samples.length);

      final ratio = g1200.magnitudeSquared() / g1800.magnitudeSquared();
      expect(ratio, greaterThan(10.0),
          reason: 'on-target energy should dominate off-target by >10x',);
    });

    test('feedRange and feed produce equivalent results', () {
      const sampleRate = 22050;
      final samples = _sine(1200.0, sampleRate, 100);

      final ga = GoertzelFilter(
        targetFrequency: 1200.0,
        sampleRate: sampleRate,
      );
      final gb = GoertzelFilter(
        targetFrequency: 1200.0,
        sampleRate: sampleRate,
      );

      for (final s in samples) {
        ga.feed(s);
      }
      gb.feedRange(samples, 0, samples.length);

      expect(
        ga.magnitudeSquared(),
        closeTo(gb.magnitudeSquared(), 1e-6),
      );
      expect(ga.sampleCount, equals(gb.sampleCount));
    });

    test('reset clears state', () {
      const sampleRate = 22050;
      final samples = _sine(1200.0, sampleRate, 220);
      final g = GoertzelFilter(
        targetFrequency: 1200.0,
        sampleRate: sampleRate,
      );
      g.feedRange(samples, 0, samples.length);
      expect(g.magnitudeSquared(), greaterThan(1000.0));

      g.reset();
      expect(g.magnitudeSquared(), equals(0.0));
      expect(g.sampleCount, equals(0));
    });

    test('returns zero on empty input', () {
      final g = GoertzelFilter(
        targetFrequency: 1200.0,
        sampleRate: 22050,
      );
      expect(g.magnitudeSquared(), equals(0.0));
      expect(g.normalizedMagnitudeSquared(), equals(0.0));
    });

    test('asserts on invalid configuration', () {
      expect(
        () => GoertzelFilter(targetFrequency: 0.0, sampleRate: 22050),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => GoertzelFilter(targetFrequency: 1200.0, sampleRate: 0),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => GoertzelFilter(
          targetFrequency: 20000.0, // above Nyquist of 22050 Hz / 2
          sampleRate: 22050,
        ),
        throwsA(isA<AssertionError>()),
      );
    });
  });
}
