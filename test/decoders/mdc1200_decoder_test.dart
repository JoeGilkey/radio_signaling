// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:radio_signaling/radio_signaling.dart';
import 'package:radio_signaling/tools.dart';
import 'package:test/test.dart';

/// Every test in this file is currently skipped.
///
/// The `Mdc1200Synthesizer` was originally written to round-trip with
/// a Goertzel decoder that included a differential decode step. Both
/// the differential encoder (in the synthesizer) and the differential
/// decoder (in the framing pipeline) were removed in the rev that
/// pivoted the decoder to match a working C# reference; the C# reference
/// treats demodulated bits as data bits directly (no differential
/// encoding in the on-air protocol), which is what's needed to decode
/// real off-air audio.
///
/// The synthesizer was NOT updated to match the same model. Removing
/// only its differential-encode step (without changing the underlying
/// FSK polarity or preamble pattern) produces audio that the corrected
/// decoder doesn't recognize either. Resolving the synthesizer's
/// fidelity to the real protocol is its own piece of work (the
/// modulator probably needs MSK-style continuous-phase shaping rather
/// than plain phase-continuous FSK, and the preamble's relationship
/// to the symbol clock needs to be re-derived from a real burst). The
/// existing real-audio test coverage is in
/// `mdc1200_real_audio_test.dart`.
///
/// Re-enable these tests by removing the `skip:` argument on each one
/// once the synthesizer round-trips through the multi-phase decoder
/// against a real-audio reference fixture.
const _synthSkipReason =
    'pending synthesizer rewrite; decoder is validated against real '
    'audio in mdc1200_real_audio_test.dart';

/// Collects all signals emitted in a 2-second wall-clock window or
/// until the bus emits its first event, whichever comes first.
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
  group('Mdc1200Decoder synthesized burst', () {
    test('decodes a synthesized PTT-ID burst', () async {
      final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
        ..register(Mdc1200Decoder(
          demodulator: Mdc1200Demodulator.goertzel,
        ),);

      final audio = Mdc1200Synthesizer.ptt(unitId: 0xB147);
      final signals = await _runWithAudio(bus, audio);

      final ptts = signals
          .whereType<Mdc1200Event>()
          .where((e) =>
              e.opcode == Mdc1200Opcode.pttId &&
              e.unitId == 'B147' &&
              e.passedIntegrityChecks,)
          .toList();
      expect(ptts, isNotEmpty);
      await bus.dispose();
    }, skip: _synthSkipReason,);

    test('decodes emergency burst across full unit ID range', () async {
      final unitIds = <int>[0x0001, 0x1234, 0x9999, 0xABCD, 0xFFFF];
      for (final unitId in unitIds) {
        final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
          ..register(Mdc1200Decoder(
            demodulator: Mdc1200Demodulator.goertzel,
          ),);

        final audio = Mdc1200Synthesizer.emergency(unitId: unitId);
        final signals = await _runWithAudio(bus, audio);
        final expectedId =
            unitId.toRadixString(16).padLeft(4, '0').toUpperCase();
        final hit = signals
            .whereType<Mdc1200Event>()
            .where((e) =>
                e.opcode == Mdc1200Opcode.emergency &&
                e.unitId == expectedId &&
                e.passedIntegrityChecks,)
            .toList();
        expect(hit, isNotEmpty);
        await bus.dispose();
      }
    }, skip: _synthSkipReason,);

    test('decode time is within 200 ms of the start of the burst', () async {
      final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
        ..register(Mdc1200Decoder(
          demodulator: Mdc1200Demodulator.goertzel,
        ),);

      final audio = Mdc1200Synthesizer.ptt(unitId: 0x1234);
      final signals = await _runWithAudio(bus, audio);
      final ptt = signals
          .whereType<Mdc1200Event>()
          .firstWhere((e) => e.opcode == Mdc1200Opcode.pttId);
      expect(ptt.streamTime.inMilliseconds, lessThan(200));
      await bus.dispose();
    }, skip: _synthSkipReason,);

    test('chunk size does not affect decode correctness', () async {
      for (final chunkSize in <int>[1, 7, 32, 256, 4096]) {
        final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
          ..register(Mdc1200Decoder(
            demodulator: Mdc1200Demodulator.goertzel,
          ),);

        final audio = Mdc1200Synthesizer.ptt(unitId: 0xDEAD);
        final signals =
            await _runWithAudio(bus, audio, chunkSize: chunkSize);
        final hit = signals
            .whereType<Mdc1200Event>()
            .where((e) => e.unitId == 'DEAD' && e.passedIntegrityChecks)
            .toList();
        expect(hit, isNotEmpty);
        await bus.dispose();
      }
    }, skip: _synthSkipReason,);

    test('handles back-to-back bursts', () async {
      final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
        ..register(Mdc1200Decoder(
          demodulator: Mdc1200Demodulator.goertzel,
        ),);

      final burst1 = Mdc1200Synthesizer.ptt(unitId: 0x1111);
      final burst2 = Mdc1200Synthesizer.ptt(unitId: 0x2222);
      final combined = <double>[...burst1, ...burst2];

      final signals = await _runWithAudio(bus, combined);
      final ids = signals
          .whereType<Mdc1200Event>()
          .where((e) => e.passedIntegrityChecks)
          .map((e) => e.unitId)
          .toSet();
      expect(ids, containsAll(<String>['1111', '2222']));
      await bus.dispose();
    }, skip: _synthSkipReason,);

    test('multi-phase demodulator also decodes a synthetic PTT-ID',
        () async {
      final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
        ..register(Mdc1200Decoder(
          demodulator: Mdc1200Demodulator.multiPhase,
        ),);

      final audio = Mdc1200Synthesizer.ptt(unitId: 0xCAFE);
      final signals = await _runWithAudio(bus, audio);

      final hit = signals
          .whereType<Mdc1200Event>()
          .where((e) =>
              e.opcode == Mdc1200Opcode.pttId &&
              e.unitId == 'CAFE' &&
              e.passedIntegrityChecks,)
          .toList();
      expect(hit, isNotEmpty);
      await bus.dispose();
    }, skip: _synthSkipReason,);
  });
}
