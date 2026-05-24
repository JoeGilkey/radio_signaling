// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:typed_data';

import '../../core/decoded_signal.dart';
import '../../core/pcm_format.dart';
import '../../core/signal_decoder.dart';

/// Decoded event from the Motorola "Fireground" / FDNY-style unit-ID
/// signaling protocol.
///
/// This is a placeholder until the v0.2+ implementation lands. The
/// shape is provisional and may change before the decoder ships.
final class FiregroundEvent extends DecodedSignal {
  /// Constructs a fireground event.
  FiregroundEvent({
    required this.unitId,
    required Uint8List rawBytes,
    required super.streamTime,
    required super.quality,
    required super.passedIntegrityChecks,
  })  : rawBytes = Uint8List.fromList(rawBytes),
        super(decoderId: 'fireground');

  /// Unit ID as displayed on the radio's screen. Format is system-
  /// specific; common formats include 4-digit numeric (e.g. `"1234"`)
  /// and 5-digit numeric (e.g. `"12345"`).
  final String unitId;

  /// Raw decoded bytes for downstream interpretation.
  final Uint8List rawBytes;

  @override
  String toString() => 'FiregroundEvent(unit=$unitId, '
      'q=${quality.toStringAsFixed(2)}, '
      'integrity=$passedIntegrityChecks)';
}

/// Decoder for Motorola "Fireground" / FDNY-style conventional analog
/// unit-ID signaling.
///
/// # Status: NOT YET IMPLEMENTED
///
/// Often misnamed "P25 on analog" — this is in fact a Motorola
/// proprietary low-speed data burst that carries a unit ID over analog
/// FM voice channels, similar in modulation to MDC-1200 but with
/// different framing and payload format. It is used by FDNY and other
/// large municipal fire-ground operations.
///
/// The protocol is less well-documented than MDC-1200 and will require
/// sample collection plus iterative reverse engineering against
/// captured fire-ground audio. The API exposed by this class is
/// committed; the implementation will land in a future release without
/// breaking existing consumers.
///
/// ## Why publish the stub now
///
/// So consumer code that wants to be ready for both MDC-1200 and
/// fireground can register both decoders today and have the fireground
/// stream simply be empty until v0.2+ ships. No conditional code in
/// the consumer.
final class FiregroundDecoder implements SignalDecoder {
  /// Creates a fireground decoder. Currently a no-op pending v0.2+.
  FiregroundDecoder({PcmFormat format = PcmFormat.pcm22050Mono})
      : _format = format;

  final PcmFormat _format;

  @override
  String get decoderId => 'fireground';

  @override
  PcmFormat get preferredFormat => _format;

  @override
  bool accepts(PcmFormat format) => format == preferredFormat;

  @override
  void processSamples(
    List<double> samples, {
    required Duration streamPositionStart,
    required SignalEmitter emit,
  }) {
    // Intentionally empty. Consumers register this decoder for forward
    // compatibility; it will start emitting events when the v0.2+
    // implementation lands.
  }

  @override
  void reset() {
    // No state to reset yet.
  }
}
