// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:io';
import 'dart:typed_data';

import 'package:radio_signaling/radio_signaling.dart';

/// A WAV file read from disk, converted to mono float samples in
/// [-1.0, 1.0] and tagged with the [PcmFormat] the decoder should
/// accept it as.
final class TestWavFile {
  const TestWavFile({
    required this.path,
    required this.format,
    required this.samples,
  });

  /// Path the file was loaded from (for diagnostics).
  final String path;

  /// PCM format suitable for passing to a decoder.
  final PcmFormat format;

  /// Mono samples in [-1.0, 1.0].
  final List<double> samples;
}

/// Loads a WAV file from `test/data/<name>` and returns it as mono
/// floats. Supports 16-bit linear PCM, mono or stereo; stereo is
/// downmixed.
///
/// Throws if the file is missing or in an unsupported format.
/// Sample-rate-specific tests should check `wav.format` matches what
/// they're testing against.
TestWavFile loadTestWav(String name) {
  final path = 'test/data/$name';
  final file = File(path);
  if (!file.existsSync()) {
    throw StateError('Test WAV missing: $path');
  }
  final bytes = file.readAsBytesSync();
  if (bytes.length < 44) {
    throw FormatException('File too short to be a WAV: $path');
  }
  if (!_match(bytes, 0, 'RIFF') || !_match(bytes, 8, 'WAVE')) {
    throw FormatException('Not a RIFF/WAVE file: $path');
  }

  final view =
      ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);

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
    throw FormatException('Missing fmt chunk: $path');
  }
  if (audioFormat != 1) {
    throw FormatException(
      'Only linear PCM supported, got format $audioFormat: $path',
    );
  }
  if (bitsPerSample != 16) {
    throw FormatException(
      'Only 16-bit PCM supported, got $bitsPerSample-bit: $path',
    );
  }
  if (dataBytes == null) {
    throw FormatException('Missing data chunk: $path');
  }

  // Decode int16 samples. Copy first to handle odd byte alignment.
  final aligned = dataBytes.offsetInBytes.isOdd
      ? Uint8List.fromList(dataBytes)
      : dataBytes;
  final int16 = Int16List.view(
    aligned.buffer,
    aligned.offsetInBytes,
    aligned.lengthInBytes ~/ 2,
  );

  // Downmix stereo to mono if needed, then convert to floats.
  late final List<double> mono;
  if (channels == 1) {
    mono = List<double>.generate(int16.length, (i) => int16[i] / 32768.0);
  } else if (channels == 2) {
    mono = List<double>.generate(
      int16.length ~/ 2,
      (i) => (int16[i * 2] + int16[i * 2 + 1]) / 2.0 / 32768.0,
    );
  } else {
    throw FormatException('Unsupported channel count $channels: $path');
  }

  final PcmFormat fmt;
  switch (sampleRate) {
    case 8000:
      fmt = PcmFormat.pcm8000Mono;
    case 22050:
      fmt = PcmFormat.pcm22050Mono;
    case 44100:
      fmt = PcmFormat.pcm44100Mono;
    case 48000:
      fmt = PcmFormat.pcm48000Mono;
    default:
      throw FormatException(
        'Unsupported sample rate $sampleRate (file: $path)',
      );
  }

  return TestWavFile(path: path, format: fmt, samples: mono);
}

bool _match(Uint8List bytes, int offset, String tag) {
  for (var i = 0; i < tag.length; i++) {
    if (bytes[offset + i] != tag.codeUnitAt(i)) return false;
  }
  return true;
}
