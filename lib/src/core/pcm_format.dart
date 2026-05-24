// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:meta/meta.dart';

/// Describes the PCM audio format flowing into a [DecoderBus].
///
/// All decoders in this package consume mono PCM. If your source is stereo,
/// mix it down before pushing into the bus.
///
/// The sample rate is the most consequential parameter: decoder bit-clock
/// recovery uses it to convert audio samples to symbol periods. A mismatch
/// between declared and actual sample rate will silently produce garbage
/// decodes.
@immutable
final class PcmFormat {
  /// Constructs a [PcmFormat]. The [sampleRate] is in Hz.
  const PcmFormat({required this.sampleRate})
      : assert(sampleRate > 0, 'sampleRate must be positive');

  /// 22050 Hz mono — the recommended format for this package.
  ///
  /// This rate is a comfortable fit for the 1200/1800 Hz tones used by
  /// MDC-1200 and similar low-baud FSK signaling: 18.4 samples per symbol
  /// at 1200 baud, well above Nyquist and well below wasteful.
  static const PcmFormat pcm22050Mono = PcmFormat(sampleRate: 22050);

  /// 8000 Hz mono — the minimum usable rate.
  ///
  /// At 8 kHz, the 1800 Hz space tone is only 4.4x oversampled. Decoding
  /// still works but quality scores will be lower than at 22050 Hz.
  static const PcmFormat pcm8000Mono = PcmFormat(sampleRate: 8000);

  /// 44100 Hz mono — common audio source rate.
  ///
  /// Works fine but wastes cycles. Prefer downsampling to 22050 Hz at the
  /// source if you have the option.
  static const PcmFormat pcm44100Mono = PcmFormat(sampleRate: 44100);

  /// 48000 Hz mono — typical for modern audio interfaces and SDR
  /// capture chains.
  ///
  /// The recommended sample rate for the P25/TPS detector: gives a
  /// comfortable 10 samples per symbol at 4800 baud C4FM.
  static const PcmFormat pcm48000Mono = PcmFormat(sampleRate: 48000);

  /// Sample rate in samples per second (Hz).
  final int sampleRate;

  /// Samples per millisecond at this rate.
  double get samplesPerMs => sampleRate / 1000.0;

  @override
  bool operator ==(Object other) =>
      other is PcmFormat && other.sampleRate == sampleRate;

  @override
  int get hashCode => sampleRate.hashCode;

  @override
  String toString() => 'PcmFormat(${sampleRate}Hz mono)';
}
