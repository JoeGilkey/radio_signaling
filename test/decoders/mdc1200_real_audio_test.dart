// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:radio_signaling/radio_signaling.dart';
import 'package:test/test.dart';

import '../_support/test_wav.dart';

/// Pushes [samples] through [bus] in chunks and collects every signal
/// it emits. Used by every test in this file; declared here rather
/// than shared with the synthesized-burst test file because that
/// helper has a different early-exit behavior we don't want here.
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

/// Extracts the (unitId, opcode, arg) triples from the integrity-
/// passing MDC events in [signals].
Set<({String unitId, Mdc1200Opcode opcode, int arg})> _mdcTriples(
  List<DecodedSignal> signals,
) {
  return signals
      .whereType<Mdc1200Event>()
      .where((e) => e.passedIntegrityChecks)
      .map((e) => (
            unitId: e.unitId,
            opcode: e.opcode,
            arg: e.rawArg,
          ),)
      .toSet();
}

void main() {
  group('Mdc1200Decoder real off-air audio', () {
    // The decoder under test in this file is the multi-phase
    // demodulator: the only path that actually decodes real off-air
    // audio. Goertzel doesn't lock on these signals and will not
    // produce decodes (see mdc1200_decoder_test.dart for synthetic
    // tests of Goertzel, all skip-marked pending synthesizer fix).

    test('decodes Mdc_burst.mp3 → unit 6513 PTT-ID (pre)', () async {
      final wav = loadTestWav('mdc1200_burst.wav');
      final bus = DecoderBus(format: wav.format)
        ..register(Mdc1200Decoder(format: wav.format));
      final signals = await _runWithAudio(bus, wav.samples);

      final triples = _mdcTriples(signals);
      expect(
        triples,
        contains((
          unitId: '6513',
          opcode: Mdc1200Opcode.pttId,
          arg: 0x80, // pre-ID
        ),),
        reason: 'expected unit 6513 PTT-ID(pre); got: $triples',
      );

      await bus.dispose();
    });

    test('decodes Mdc_preamble.mp3 → unit 6522 PTT-ID (post)', () async {
      final wav = loadTestWav('mdc1200_preamble.wav');
      final bus = DecoderBus(format: wav.format)
        ..register(Mdc1200Decoder(format: wav.format));
      final signals = await _runWithAudio(bus, wav.samples);

      final triples = _mdcTriples(signals);
      expect(
        triples,
        contains((
          unitId: '6522',
          opcode: Mdc1200Opcode.pttId,
          arg: 0x00, // post-ID
        ),),
        reason: 'expected unit 6522 PTT-ID(post); got: $triples',
      );

      await bus.dispose();
    });

    test('decodes Mdc1200_taiwan.mp3 → multiple bursts', () async {
      final wav = loadTestWav('mdc1200_taiwan.wav');
      final bus = DecoderBus(format: wav.format)
        ..register(Mdc1200Decoder(format: wav.format));
      final signals = await _runWithAudio(bus, wav.samples);

      final triples = _mdcTriples(signals);
      // Real fireground traffic: multiple units, multiple bursts.
      // The Python reference port finds at minimum these three unit
      // events. Allow others to also appear (consensus may produce
      // dup decodes from different demodulator phases).
      final unitsSeen = triples.map((t) => t.unitId).toSet();
      expect(unitsSeen, contains('6522'),
          reason: 'unit 6522 missing from $unitsSeen',);
      expect(unitsSeen, contains('6239'),
          reason: 'unit 6239 missing from $unitsSeen',);

      await bus.dispose();
    });

    test('no false positives on silence', () async {
      // Sanity: an empty buffer must not produce any integrity-
      // passing decodes, even with multi-phase running 5 demods.
      final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
        ..register(Mdc1200Decoder());
      final silence = List<double>.filled(22050 * 2, 0.0);
      final signals = await _runWithAudio(bus, silence);

      final triples = _mdcTriples(signals);
      expect(triples, isEmpty,
          reason: 'decoder false-positive on silence: $triples',);

      await bus.dispose();
    });
  });
}
