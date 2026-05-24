// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// Pure-Dart decoders for public-safety radio signaling protocols
/// (MDC-1200, P25/TPS, with more to come) from PCM audio.
///
/// This package is **decoders only**: no audio capture, no playback, no
/// MP3 handling, no HTTP fetching. The consumer pushes mono PCM into a
/// [DecoderBus]; the bus emits a stream of [DecodedSignal] events.
///
/// ## Quickstart
///
/// ```dart
/// import 'package:radio_signaling/radio_signaling.dart';
///
/// final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
///   ..register(Mdc1200Decoder());
///
/// bus.signals
///     .where((s) => s.passedIntegrityChecks)
///     .listen((s) {
///       if (s is Mdc1200Event) {
///         print('Unit ${s.unitId} pressed PTT (opcode=${s.opcode.name})');
///       }
///     });
///
/// // Feed PCM from wherever you get audio:
/// bus.pushFloat32(samples);
/// ```
///
/// ## What this package decodes
///
/// - **MDC-1200** (v0.1): full protocol implementation with sync
///   detection, 16×7 block de-interleaver, payload extraction, and
///   verified CRC. See [Mdc1200Decoder].
/// - **TPS / P25 Phase 1** (v0.2, detection-only): C4FM symbol
///   slicing, P25 frame sync detection, partial NID decode (NAC,
///   DUID, BCH integrity). See [TpsDetector]. Payload decoding
///   (unit IDs, emergency flags) is a future version.
/// - **Motorola Fireground**: API stub present, not yet implemented.
///   See [FiregroundDecoder].
///
/// ## Test-signal synthesis
///
/// For unit tests and CI, the package ships a separate library that
/// can synthesize known-good audio bursts:
///
/// ```dart
/// import 'package:radio_signaling/tools.dart';
///
/// final pcm = Mdc1200Synthesizer.ptt(unitId: 0xB147);
/// ```
///
/// Kept in a separate import so the synthesizer doesn't bloat
/// production binaries that only need the decoders.
library;

export 'src/core/decoded_signal.dart';
export 'src/core/decoder_bus.dart';
export 'src/core/pcm_format.dart';
export 'src/core/signal_decoder.dart';
export 'src/decoders/fireground/fireground_decoder.dart';
export 'src/decoders/mdc1200/mdc1200_decoder.dart';
export 'src/decoders/mdc1200/mdc1200_event.dart';
export 'src/decoders/p25/tps_detector.dart';
export 'src/decoders/p25/tps_event.dart';
