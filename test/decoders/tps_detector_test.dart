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
  group('TpsDetector end-to-end', () {
    test('detects a synthesized P25 burst with default NAC and TSBK DUID',
        () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      // Default: NAC=0x293, DUID=0x7 (TSBK).
      final audio = C4fmSynthesizer.generate();
      final signals = await _runWithAudio(bus, audio);

      expect(signals, isNotEmpty,
          reason: 'TPS detector produced no output on clean synth burst',);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isNotEmpty, reason: 'no TpsBurstEvent in output');

      // We expect exactly one burst at clean SNR with default params.
      final hit = tps.firstWhere(
        (e) => e.passedIntegrityChecks,
        orElse: () => throw StateError('no integrity-passing burst found; '
            'got: ${tps.map((e) => e.toString()).join(", ")}',),
      );

      expect(hit.nac, equals(0x293), reason: 'NAC mismatch');
      expect(hit.duid, equals(0x7), reason: 'DUID mismatch');
      expect(hit.dataUnitType, equals(P25DataUnitType.tsbk),
          reason: 'data unit type mismatch',);
      expect(hit.nidIntegrityOk, isTrue);
      expect(hit.quality, greaterThan(0.5));

      await bus.dispose();
    });

    test('detects bursts at various NAC values', () async {
      for (final nac in <int>[0x000, 0x001, 0x293, 0x7FF, 0xFFF]) {
        final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
          ..register(TpsDetector());

        final audio = C4fmSynthesizer.generate(nac: nac);
        final signals = await _runWithAudio(bus, audio);

        final hit = signals
            .whereType<TpsBurstEvent>()
            .where((e) => e.passedIntegrityChecks)
            .toList();
        expect(hit, isNotEmpty,
            reason: 'no integrity-passing burst for NAC '
                '0x${nac.toRadixString(16)}',);
        expect(hit.first.nac, equals(nac),
            reason: 'NAC mismatch for 0x${nac.toRadixString(16)}',);

        await bus.dispose();
      }
    });

    test('detects bursts at various DUID values', () async {
      // Each DUID should produce a burst with the correct data-unit type.
      final cases = <int, P25DataUnitType>{
        0x0: P25DataUnitType.hdu,
        0x3: P25DataUnitType.tduWithoutLc,
        0x5: P25DataUnitType.ldu1,
        0x7: P25DataUnitType.tsbk,
        0xA: P25DataUnitType.ldu2,
        0xC: P25DataUnitType.pdu,
        0xF: P25DataUnitType.tduWithLc,
      };
      for (final entry in cases.entries) {
        final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
          ..register(TpsDetector());

        final audio = C4fmSynthesizer.generate(duid: entry.key);
        final signals = await _runWithAudio(bus, audio);

        final hit = signals
            .whereType<TpsBurstEvent>()
            .where((e) => e.passedIntegrityChecks)
            .toList();
        expect(hit, isNotEmpty,
            reason: 'no burst for DUID 0x${entry.key.toRadixString(16)}',);
        expect(hit.first.duid, equals(entry.key));
        expect(hit.first.dataUnitType, equals(entry.value));

        await bus.dispose();
      }
    });

    test('no false positives on silence', () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      // 1 second of zero samples.
      final silence = List<double>.filled(48000, 0.0);
      final signals = await _runWithAudio(bus, silence);

      final tps = signals.whereType<TpsBurstEvent>().toList();
      expect(tps, isEmpty,
          reason: 'expected zero TPS detections on silence; got: $tps',);

      await bus.dispose();
    });

    test('handles back-to-back bursts', () async {
      final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
        ..register(TpsDetector());

      final burst1 = C4fmSynthesizer.generate(nac: 0x111);
      final burst2 = C4fmSynthesizer.generate(nac: 0x222);
      final combined = <double>[...burst1, ...burst2];

      final signals = await _runWithAudio(bus, combined);

      final nacs = signals
          .whereType<TpsBurstEvent>()
          .where((e) => e.passedIntegrityChecks)
          .map((e) => e.nac)
          .toSet();
      expect(nacs, containsAll(<int>[0x111, 0x222]));

      await bus.dispose();
    });
  });
}
