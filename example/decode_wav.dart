// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:io';
import 'dart:typed_data';

import 'package:radio_signaling/radio_signaling.dart';

/// Minimal CLI: read a 16-bit mono PCM WAV file, run MDC-1200 decoder,
/// print decoded events.
///
/// Usage:
///   dart run example/decode_wav.dart path/to/recording.wav
///
/// To generate a test file from the synthesizer:
///   dart run example/synthesize_wav.dart out.wav
Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('Usage: dart run example/decode_wav.dart <input.wav>');
    exitCode = 64; // EX_USAGE
    return;
  }

  final path = args[0];
  final file = File(path);
  if (!file.existsSync()) {
    stderr.writeln('File not found: $path');
    exitCode = 66; // EX_NOINPUT
    return;
  }

  final WavData wav;
  try {
    wav = WavData.parse(await file.readAsBytes());
  } on FormatException catch (e) {
    stderr.writeln('Could not parse $path: ${e.message}');
    exitCode = 65; // EX_DATAERR
    return;
  }

  if (wav.channels != 1) {
    stderr.writeln('Expected mono audio; got ${wav.channels}-channel.');
    exitCode = 65;
    return;
  }

  stdout.writeln('Loaded ${wav.samples.length} samples at ${wav.sampleRate} Hz '
      '(${(wav.samples.length / wav.sampleRate).toStringAsFixed(2)}s)');

  final format = PcmFormat(sampleRate: wav.sampleRate);
  final bus = DecoderBus(format: format)..register(Mdc1200Decoder());

  // Register the TPS detector if the sample rate supports it (≥ 19200 Hz).
  // Otherwise note in the output that TPS detection is skipped.
  try {
    bus.register(TpsDetector(format: format));
  } on ArgumentError {
    stderr.writeln(
      'Note: sample rate ${wav.sampleRate} Hz is too low for TPS '
      'detection (need ≥ 19200 Hz). Running MDC-1200 only.',
    );
  }

  var totalDecodes = 0;
  final sub = bus.signals.listen((s) {
    totalDecodes++;
    if (s is Mdc1200Event) {
      stdout.writeln('[${_format(s.streamTime)}] $s');
    } else if (s is TpsBurstEvent) {
      stdout.writeln('[${_format(s.streamTime)}] $s');
    } else {
      stdout.writeln('[${_format(s.streamTime)}] $s');
    }
  });

  // Feed in 4096-sample chunks to mimic realistic streaming.
  const chunkSize = 4096;
  final floatBuffer = Float32List(chunkSize);
  for (var offset = 0; offset < wav.samples.length; offset += chunkSize) {
    final end = (offset + chunkSize < wav.samples.length)
        ? offset + chunkSize
        : wav.samples.length;
    final len = end - offset;
    for (var i = 0; i < len; i++) {
      floatBuffer[i] = wav.samples[offset + i] / 32768.0;
    }
    bus.pushFloat32(
      len == chunkSize ? floatBuffer : floatBuffer.sublist(0, len),
    );
    // Yield so the broadcast stream can deliver synchronously-emitted
    // events before we push the next chunk.
    await Future<void>.delayed(Duration.zero);
  }

  await Future<void>.delayed(const Duration(milliseconds: 100));
  await sub.cancel();
  await bus.dispose();

  stdout.writeln('Done. $totalDecodes decode(s).');
}

String _format(Duration d) {
  final ms = d.inMilliseconds;
  return '${(ms / 1000).toStringAsFixed(3)}s';
}

/// Minimal WAV reader for 16-bit linear PCM, mono or stereo.
///
/// This is intentionally a small reader for the example only — for
/// production audio loading, prefer `package:wav` or your framework's
/// audio file reader.
final class WavData {
  WavData({
    required this.sampleRate,
    required this.channels,
    required this.samples,
  });

  final int sampleRate;
  final int channels;
  final Int16List samples;

  /// Parse a WAV file from raw bytes.
  ///
  /// Supports 16-bit linear PCM (`AudioFormat = 1`) only. Throws
  /// [FormatException] for any other format.
  static WavData parse(Uint8List bytes) {
    if (bytes.length < 44) {
      throw const FormatException('File too short to be a WAV');
    }
    if (!_match(bytes, 0, 'RIFF') || !_match(bytes, 8, 'WAVE')) {
      throw const FormatException('Not a RIFF/WAVE file');
    }

    final view = ByteData.view(bytes.buffer, bytes.offsetInBytes,
        bytes.lengthInBytes,);

    var pos = 12;
    int? sampleRate;
    int? channels;
    int? bitsPerSample;
    int? audioFormat;
    Uint8List? dataBytes;

    while (pos + 8 <= bytes.length) {
      final chunkId = String.fromCharCodes(bytes.sublist(pos, pos + 4));
      final chunkSize = view.getUint32(pos + 4, Endian.little);
      final chunkStart = pos + 8;

      if (chunkId == 'fmt ') {
        audioFormat = view.getUint16(chunkStart, Endian.little);
        channels = view.getUint16(chunkStart + 2, Endian.little);
        sampleRate = view.getUint32(chunkStart + 4, Endian.little);
        bitsPerSample = view.getUint16(chunkStart + 14, Endian.little);
      } else if (chunkId == 'data') {
        dataBytes = bytes.sublist(chunkStart, chunkStart + chunkSize);
      }
      // Chunks are 2-byte aligned.
      pos = chunkStart + chunkSize + (chunkSize.isOdd ? 1 : 0);
    }

    if (sampleRate == null ||
        channels == null ||
        bitsPerSample == null ||
        audioFormat == null) {
      throw const FormatException('Missing fmt chunk');
    }
    if (audioFormat != 1) {
      throw FormatException(
          'Only linear PCM (format 1) supported, got format $audioFormat',);
    }
    if (bitsPerSample != 16) {
      throw FormatException(
          'Only 16-bit PCM supported, got $bitsPerSample-bit',);
    }
    if (dataBytes == null) {
      throw const FormatException('Missing data chunk');
    }

    // Int16List.view requires 2-byte alignment of the offset. If the
    // data chunk happens to start at an odd byte boundary, copy to a
    // fresh buffer instead.
    final Int16List samples;
    if (dataBytes.offsetInBytes.isOdd) {
      final copy = Uint8List.fromList(dataBytes);
      samples = Int16List.view(
        copy.buffer,
        copy.offsetInBytes,
        copy.lengthInBytes ~/ 2,
      );
    } else {
      samples = Int16List.view(
        dataBytes.buffer,
        dataBytes.offsetInBytes,
        dataBytes.lengthInBytes ~/ 2,
      );
    }

    // Mix to mono if stereo.
    if (channels == 1) {
      return WavData(
        sampleRate: sampleRate,
        channels: 1,
        samples: Int16List.fromList(samples),
      );
    } else if (channels == 2) {
      final mono = Int16List(samples.length ~/ 2);
      for (var i = 0; i < mono.length; i++) {
        mono[i] = ((samples[i * 2] + samples[i * 2 + 1]) ~/ 2);
      }
      return WavData(
        sampleRate: sampleRate,
        channels: 1, // we've downmixed
        samples: mono,
      );
    } else {
      throw FormatException('Unsupported channel count: $channels');
    }
  }

  static bool _match(Uint8List bytes, int offset, String tag) {
    for (var i = 0; i < tag.length; i++) {
      if (bytes[offset + i] != tag.codeUnitAt(i)) return false;
    }
    return true;
  }
}
