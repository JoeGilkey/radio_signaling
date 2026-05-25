// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:radio_signaling/radio_signaling.dart';
import 'package:test/test.dart';

import '../_support/test_wav.dart';

/// Pushes samples through the bus in chunks and collects all signals.
/// Mirrors the helper in the synth-based test file (kept local because
/// the two files have slightly different early-exit semantics).
Future<List<DecodedSignal>> _runWithAudio(
  DecoderBus bus,
  List<double> samples, {
  int chunkSize = 4096,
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
  group('TpsDetector real off-air audio', () {
    test(
        'detects the P25 frame sync in canonical Motorola TPS audio '
        '(tps_motorola.wav)', () async {
      final wav = loadTestWav('tps_motorola.wav');
      expect(wav.format, equals(PcmFormat.pcm48000Mono),
          reason: 'tps_motorola.wav must be 48 kHz mono',);

      final bus = DecoderBus(format: wav.format)
        ..register(TpsDetector(format: wav.format));
      final signals = await _runWithAudio(bus, wav.samples);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      // The Python reference detector finds one strong peak at
      // sample 3206 (≈67 ms) with normalized correlation +0.676.
      // We expect at least one detection here.
      expect(tps, isNotEmpty,
          reason: 'no TPS detections in canonical Motorola TPS audio; got '
              '${signals.length} signals total',);

      // Find the strongest detection and check its properties.
      final strongest = tps.reduce(
        (a, b) => a.correlationStrength > b.correlationStrength ? a : b,
      );

      // The ML-based NID decoder produces a best-guess NAC/DUID for
      // every detection, with `nidIntegrityOk` indicating whether the
      // confidence gap exceeded the reliability threshold.
      //
      // On this fixture (recompressed via modest-bitrate MP3), the
      // confidence gap (1.21% relative) sits well below the reliability
      // threshold (13%). So NAC/DUID populate as the decoder's best
      // guess, but `nidIntegrityOk` is false — the caller should not
      // trust the values without corroboration. On uncompressed
      // discriminator-tap audio, the same code path would produce
      // confident decodes with `nidIntegrityOk = true`.
      //
      // The specific best-guess on this fixture is NAC=0xF6B, DUID=0x8
      // — internally consistent across decoder configurations, but
      // below the empirical reliability threshold. We don't assert the
      // specific value here because (a) it's a best-guess we don't
      // claim correctness for, and (b) a slightly different audio file
      // could shift the best-guess.
      expect(strongest.nac, isNotNull,
          reason: 'ML decoder should always produce a best-guess NAC',);
      expect(strongest.duid, isNotNull);
      expect(strongest.dataUnitType, isNotNull);
      expect(strongest.nidIntegrityOk, isFalse,
          reason: 'MP3-quality fixture should be below confidence threshold; '
              'integrity_ok=true would indicate audio quality improved',);
      expect(strongest.passedIntegrityChecks, isFalse);

      // Correlation should be strong on real audio (real-world bursts
      // peak around 0.55-0.70 per the Python reference).
      expect(strongest.correlationStrength, greaterThan(0.5),
          reason: 'real-audio correlation too low: '
              '${strongest.correlationStrength}',);

      // Detection time should be near 67 ms (allow a window for
      // template-length / 2 offset interpretation).
      expect(
        strongest.streamTime.inMilliseconds,
        inInclusiveRange(50, 100),
        reason: 'sync should be detected near 67 ms; got '
            '${strongest.streamTime.inMilliseconds} ms',
      );

      await bus.dispose();
    });

    test(
        'detects multiple bursts in FDNY audio (tps_fdny.wav, '
        'double-TPS pattern)', () async {
      final wav = loadTestWav('tps_fdny.wav');
      expect(wav.format, equals(PcmFormat.pcm48000Mono));

      final bus = DecoderBus(format: wav.format)
        ..register(TpsDetector(format: wav.format));
      final signals = await _runWithAudio(bus, wav.samples);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      // The FDNY signature is the "double TPS burst" pattern. The
      // Python reference finds a strong pair at ≈1286 ms and ≈1338 ms
      // (the double burst), plus some other candidates earlier in
      // the file. We require at least the double-burst pair to be
      // detected.
      expect(tps.length, greaterThanOrEqualTo(2),
          reason: 'expected ≥2 TPS detections (the FDNY double burst); '
              'got ${tps.length}',);

      // Confirm the double-burst pair is somewhere in the results.
      // We expect at least one detection in [1200, 1400] ms (the
      // window containing the double burst per the Python reference).
      final lateDetections = tps
          .where((e) =>
              e.streamTime.inMilliseconds >= 1200 &&
              e.streamTime.inMilliseconds <= 1400,)
          .toList();
      expect(lateDetections.length, greaterThanOrEqualTo(2),
          reason: 'expected ≥2 detections in the double-burst window '
              '(1200-1400 ms); got ${lateDetections.length}: '
              '${lateDetections.map((e) => '${e.streamTime.inMilliseconds}ms').join(", ")}',);

      await bus.dispose();
    });
  });
}
