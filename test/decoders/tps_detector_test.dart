// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:radio_signaling/radio_signaling.dart';
import 'package:radio_signaling/tools.dart';
import 'package:test/test.dart';

/// Collects all signals emitted while feeding [samples] into [bus] in
/// chunks of [chunkSize].
Future<List<DecodedSignal>> _runWithAudio(
  DecoderBus bus,
  List<double> samples, {
  int chunkSize = 1024,
}) async {
  final received = <DecodedSignal>[];
  final sub = bus.signals.listen(received.add);

  for (var offset = 0; offset < samples.length; offset += chunkSize) {
    final end = (offset + chunkSize < samples.length)
        ? offset + chunkSize
        : samples.length;
    bus.pushFloat32(samples.sublist(offset, end));
    await Future<void>.delayed(Duration.zero);
  }

  await Future<void>.delayed(const Duration(milliseconds: 50));
  await sub.cancel();
  return received;
}

void main() {
  group('TpsDetector detection', () {
    // The detector emits a TpsBurstEvent on every detected P25 frame sync.
    // When the audio also has a clean +3,+3,-3,-3 preamble before the
    // sync (as real TPS bursts do), it additionally attempts NID decode
    // and populates NAC/DUID. The default C4fmSynthesizer.generate uses
    // RANDOM preamble dibits, so NID decode either rejects on preamble-fit
    // or — if the preamble random sequence happens to look enough like
    // +3,+3,-3,-3 to clear the 0.4 threshold — produces a low-confidence
    // best-guess with nidIntegrityOk=false. Either way the decode is not
    // trustworthy; full NID round-trip is covered separately.

    test('detects a synthesized P25 burst', () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      // Default synthesizer: NAC=0x293, DUID=0x7 (TSBK). The detector
      // emits a sync detection on the actual sync position. The synth
      // preamble is random, so any NID decode that runs against it
      // should not be confident (nidIntegrityOk=false).
      final audio = C4fmSynthesizer.generate();
      final signals = await _runWithAudio(bus, audio);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isNotEmpty,
          reason: 'TPS detector found nothing in clean synth burst',);

      // Look at the strongest detection (the actual sync).
      final strongest = tps.reduce(
        (a, b) => a.correlationStrength > b.correlationStrength ? a : b,
      );
      // Detection-related fields should be solid.
      expect(strongest.correlationStrength, greaterThan(0.5),
          reason: 'correlation should be strong on clean synth audio',);
      expect(strongest.quality, equals(strongest.correlationStrength));

      // NID-integrity contract: random preamble means the channel
      // learner can't lock in a clean fit, so the decode (if any) must
      // not claim integrity.
      expect(strongest.nidIntegrityOk, isFalse,
          reason: 'random preamble must not produce a confident NID decode',);
      expect(strongest.passedIntegrityChecks, isFalse);

      await bus.dispose();
    });

    test('correlation is very high on clean synthetic audio', () async {
      // Sanity: synth audio is rectangular-pulse C4FM, which is
      // exactly what our template models. Correlation at the sync
      // position should be close to 1.0 (limited by mean-removal
      // numerics).
      //
      // The synth uses random dibits for the 50 preamble dibits and
      // 100 post-sync dibits, which can produce sub-threshold
      // (corr 0.55-0.65) spurious correlations elsewhere in the
      // audio. We check the STRONGEST detection — that should be the
      // actual sync — rather than the first.
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      final audio = C4fmSynthesizer.generate();
      final signals = await _runWithAudio(bus, audio);
      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isNotEmpty);
      final strongest = tps.reduce(
        (a, b) => a.correlationStrength > b.correlationStrength ? a : b,
      );
      expect(strongest.correlationStrength, greaterThan(0.9),
          reason: 'clean rectangular C4FM should give correlation > 0.9 at '
              'the sync position; got strongest=${strongest.correlationStrength}',);

      await bus.dispose();
    });

    test('detects bursts regardless of NAC value (NAC ignored in v0.3.x)',
        () async {
      // In v0.3.x the detector doesn't read NAC at all; varying NAC
      // shouldn't affect detection probability. This test just
      // confirms a burst is detected for several NAC values; it does
      // NOT assert NAC is extracted (because it isn't).
      for (final nac in <int>[0x000, 0x001, 0x293, 0x7FF, 0xFFF]) {
        final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
          ..register(TpsDetector());

        final audio = C4fmSynthesizer.generate(nac: nac);
        final signals = await _runWithAudio(bus, audio);
        final hit = signals.whereType<TpsBurstEvent>().toList();
        expect(hit, isNotEmpty,
            reason: 'no burst for NAC 0x${nac.toRadixString(16)}',);

        await bus.dispose();
      }
    });

    test('no false positives on silence', () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      final silence = List<double>.filled(48000, 0.0); // 1 sec
      final signals = await _runWithAudio(bus, silence);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isEmpty,
          reason: 'expected zero detections on silence; got: $tps',);

      await bus.dispose();
    });

    test('no false positives on white noise', () async {
      // Random noise should not produce frame-sync correlations
      // above threshold (the threshold is set well above the noise
      // floor for any reasonable sample size).
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      // 1 second of uniform white noise at moderate amplitude.
      final rng = _DeterministicRng(seed: 12345);
      final noise = List<double>.generate(48000, (_) => rng.nextDouble() * 0.4 - 0.2);
      final signals = await _runWithAudio(bus, noise);

      // We tolerate occasional false positives but the count should
      // be small. The threshold 0.55 corresponds to a false-sync
      // probability of less than ~1e-3 per sample on Gaussian noise,
      // so 48000 samples should produce a handful at most.
      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps.length, lessThan(50),
          reason: 'too many false positives on noise: ${tps.length}',);

      await bus.dispose();
    });

    test('handles back-to-back bursts', () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      final burst1 = C4fmSynthesizer.generate(nac: 0x111);
      final burst2 = C4fmSynthesizer.generate(nac: 0x222);
      final combined = <double>[...burst1, ...burst2];

      final signals = await _runWithAudio(bus, combined);
      final tps = signals.whereType<TpsBurstEvent>().toList();
      // Two distinct bursts → expect at least two detections.
      expect(tps.length, greaterThanOrEqualTo(2),
          reason: 'expected at least 2 bursts, got ${tps.length}: $tps',);

      await bus.dispose();
    });

    test('chunk size does not affect detection', () async {
      // Same audio fed at different chunk sizes should produce the
      // same detection count. Critical streaming-correctness test.
      final audio = C4fmSynthesizer.generate(nac: 0x293);
      var firstCount = -1;
      for (final chunkSize in <int>[1, 7, 32, 256, 4096]) {
        final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
          ..register(TpsDetector());
        final signals = await _runWithAudio(bus, audio, chunkSize: chunkSize);
        final count = signals.whereType<TpsBurstEvent>().length;
        if (firstCount == -1) {
          firstCount = count;
        } else {
          expect(count, equals(firstCount),
              reason: 'chunk size $chunkSize produced different count '
                  '($count vs $firstCount)',);
        }
        await bus.dispose();
      }
    });

    test('decodes NID end-to-end given the proper +3,+3,-3,-3 preamble',
        () async {
      // Build a custom burst with the exact preamble pattern the NID
      // decoder uses for phase/scale calibration, followed by a valid
      // P25 sync and NID with known NAC/DUID. The detector should
      // produce a fully-populated TpsBurstEvent.
      //
      // We hard-code the dibits to avoid importing internal classes
      // (Bch63_16, P25FrameSync) into the test.
      //
      // NAC = 0x123, DUID = 0x4 → data16 = 0x1234.
      // BCH parity (47 bits) for 0x1234 = 0x41A69DD54616 (verified by
      // round-trip in bch_63_16_test.dart).
      const nac = 0x123;
      const duid = 0x4;
      const data16 = 0x1234;
      const parity47 = 0x41A69DD54616;

      final dibits = <int>[];

      // Preamble: +3,+3,-3,-3 repeating ×12 (48 dibits).
      // +3 is dibit value 0x1 (binary 01), -3 is dibit value 0x0 (binary 00).
      for (var i = 0; i < 12; i++) {
        dibits.addAll(<int>[0x1, 0x1, 0x0, 0x0]);
      }

      // P25 frame sync = 0x5575F5FF77FF, 48 bits = 24 dibits.
      const syncHi = 0x5575F5; // upper 24 bits
      const syncLo = 0xFF77FF; // lower 24 bits
      for (var i = 22; i >= 0; i -= 2) {
        dibits.add((syncHi >> i) & 0x3);
      }
      for (var i = 22; i >= 0; i -= 2) {
        dibits.add((syncLo >> i) & 0x3);
      }

      // NID: 16 data bits MSB-first, 47 parity bits MSB-first,
      // 1 overall-parity bit.
      final nidBits = <int>[];
      for (var i = 15; i >= 0; i--) {
        nidBits.add((data16 >> i) & 1);
      }
      // 47-bit parity (only 48-bit-safe integer ops on JS).
      // Split parity47 into hi24 + lo23.
      const parityHi24 = (parity47 >> 23) & 0xFFFFFF;
      const parityLo23 = parity47 & 0x7FFFFF;
      for (var i = 23; i >= 0; i--) {
        nidBits.add((parityHi24 >> i) & 1);
      }
      for (var i = 22; i >= 0; i--) {
        nidBits.add((parityLo23 >> i) & 1);
      }
      var overallParity = 0;
      for (final b in nidBits) {
        overallParity ^= b;
      }
      nidBits.add(overallParity);
      assert(nidBits.length == 64, 'NID must be 64 bits');
      for (var i = 0; i < 64; i += 2) {
        dibits.add((nidBits[i] << 1) | nidBits[i + 1]);
      }

      // Trailing filler dibits.
      for (var i = 0; i < 30; i++) {
        dibits.add(0x1);
      }

      final audio = C4fmSynthesizer.generateRawDibits(
        dibits: dibits,
        amplitude: 0.7,
      );

      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());
      final signals = await _runWithAudio(bus, audio);
      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isNotEmpty, reason: 'no detections on custom burst');

      // The detector may emit sub-threshold-strength false positives
      // before/after the real sync (mean-removed correlation can briefly
      // exceed the 0.55 threshold during the structured preamble or
      // trailing filler regions). The real sync sits at correlation 1.0,
      // so pick the strongest detection rather than the first.
      final hit = tps.reduce(
        (a, b) => a.correlationStrength > b.correlationStrength ? a : b,
      );
      // On clean rectangular audio with the right preamble, NID
      // decode should succeed with zero or very few BCH corrections.
      expect(hit.nac, equals(nac),
          reason: 'NAC mismatch: got ${hit.nac}',);
      expect(hit.duid, equals(duid),
          reason: 'DUID mismatch: got ${hit.duid}',);
      expect(hit.dataUnitType, isNotNull);
      // Strong integrity = zero-syndrome decode. Should hold here.
      expect(hit.nidIntegrityOk, isTrue,
          reason: 'expected zero-syndrome decode on clean synth audio',);

      await bus.dispose();
    });
  });
}

/// A simple deterministic linear-congruential RNG for reproducible
/// test fixtures.
final class _DeterministicRng {
  _DeterministicRng({required int seed}) : _state = seed;

  int _state;

  /// Returns a value in [0, 1).
  double nextDouble() {
    // LCG parameters from Numerical Recipes.
    _state = ((_state * 1664525) + 1013904223) & 0xFFFFFFFF;
    return _state / 0x100000000;
  }
}
