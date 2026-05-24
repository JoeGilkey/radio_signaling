// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:io';
import 'dart:typed_data';

import 'package:radio_signaling/tools.dart';

/// Synthesize a WAV file containing a few MDC-1200 bursts, suitable
/// for feeding into `decode_wav.dart`.
///
/// Usage:
///   dart run example/synthesize_wav.dart out.wav
///
/// The generated file contains synthetic MDC-1200 bursts in the
/// real on-the-air codeword layout (112-bit interleaved blocks with
/// verified CRC). The 64 bits of inner-code redundancy per codeword
/// are synthesized as zeros — sufficient for round-tripping through
/// this package's decoder, but a real Motorola radio's error
/// correction would do more with those bits.
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('Usage: dart run example/synthesize_wav.dart <output.wav>');
    exitCode = 64;
    return;
  }
  final path = args[0];

  const sampleRate = 22050;

  // Build a sequence of bursts with short gaps between them, so the
  // decoder has to find them in a longer stream.
  final audio = <double>[
    ..._silence(500, sampleRate),
    ...Mdc1200Synthesizer.ptt(unitId: 0xB147),
    ..._silence(400, sampleRate),
    ...Mdc1200Synthesizer.emergency(unitId: 0x9999),
    ..._silence(400, sampleRate),
    ...Mdc1200Synthesizer.ptt(unitId: 0x1234),
    ..._silence(500, sampleRate),
  ];

  final samples16 = Int16List(audio.length);
  for (var i = 0; i < audio.length; i++) {
    final s = (audio[i] * 32767.0).clamp(-32768.0, 32767.0);
    samples16[i] = s.toInt();
  }

  final wavBytes = _encodeWav(samples16, sampleRate: sampleRate);
  await File(path).writeAsBytes(wavBytes);
  stdout.writeln(
      'Wrote $path: ${samples16.length} samples at $sampleRate Hz '
      '(${(samples16.length / sampleRate).toStringAsFixed(2)}s)');
}

List<double> _silence(int milliseconds, int sampleRate) {
  return List<double>.filled(milliseconds * sampleRate ~/ 1000, 0.0);
}

Uint8List _encodeWav(Int16List samples, {required int sampleRate}) {
  const channels = 1;
  const bitsPerSample = 16;
  final byteRate = sampleRate * channels * bitsPerSample ~/ 8;
  const blockAlign = channels * bitsPerSample ~/ 8;
  final dataSize = samples.length * 2;
  final fileSize = 36 + dataSize;

  final builder = BytesBuilder();
  void writeAscii(String s) => builder.add(s.codeUnits);
  void writeUint32(int v) {
    final bd = ByteData(4)..setUint32(0, v, Endian.little);
    builder.add(bd.buffer.asUint8List());
  }
  void writeUint16(int v) {
    final bd = ByteData(2)..setUint16(0, v, Endian.little);
    builder.add(bd.buffer.asUint8List());
  }

  // RIFF header
  writeAscii('RIFF');
  writeUint32(fileSize);
  writeAscii('WAVE');

  // fmt chunk
  writeAscii('fmt ');
  writeUint32(16); // chunk size
  writeUint16(1); // PCM
  writeUint16(channels);
  writeUint32(sampleRate);
  writeUint32(byteRate);
  writeUint16(blockAlign);
  writeUint16(bitsPerSample);

  // data chunk
  writeAscii('data');
  writeUint32(dataSize);
  builder.add(samples.buffer.asUint8List(
    samples.offsetInBytes,
    samples.lengthInBytes,
  ),);

  return builder.toBytes();
}
