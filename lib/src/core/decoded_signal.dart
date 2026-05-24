// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'package:meta/meta.dart';

/// Base class for any signal emitted by a [SignalDecoder].
///
/// Every concrete decoder produces a subclass of [DecodedSignal]: for
/// example, the MDC-1200 decoder emits `Mdc1200Event`. The base class
/// captures the cross-protocol metadata every decode carries:
/// when it landed in the audio stream, who decoded it, and how confident
/// the decoder is.
///
/// ## Quality
///
/// The [quality] field is in the range 0.0..1.0 and represents the
/// decoder's own confidence in the decode:
///
/// - 1.0 — frame passed all integrity checks (CRC, sync word matched
///   exactly) with strong tone margins.
/// - 0.5–0.9 — frame passed integrity checks but with marginal tone
///   margins, or matched the sync word with a tolerated bit error.
/// - 0.0–0.5 — frame failed at least one integrity check. Speculative
///   decode. The consumer can filter on [quality] to suppress these.
///
/// The exact mapping is decoder-specific; see each decoder's documentation
/// for details.
///
/// ## Streaming time
///
/// [streamTime] is the position in the consumer's audio stream where the
/// decoder believes the *start* of the signal occurred, measured from
/// the first sample ever pushed into the [DecoderBus]. This is useful for
/// correlating decodes with logged audio.
@immutable
abstract base class DecodedSignal {
  /// Constructs a [DecodedSignal]. Subclasses pass through these fields.
  const DecodedSignal({
    required this.decoderId,
    required this.streamTime,
    required this.quality,
    required this.passedIntegrityChecks,
  })  : assert(quality >= 0.0 && quality <= 1.0,
            'quality must be in [0.0, 1.0]',),
        assert(streamTime >= Duration.zero, 'streamTime must be non-negative');

  /// Identifier of the decoder that produced this signal.
  ///
  /// Stable across versions for a given protocol. Examples:
  /// `'mdc1200'`, `'fireground'`, `'dtmf'`.
  final String decoderId;

  /// Offset of the start of this signal from the first sample pushed
  /// into the [DecoderBus].
  final Duration streamTime;

  /// Decoder confidence in 0.0..1.0. See class-level docs.
  final double quality;

  /// Whether the frame passed every integrity check the decoder applies
  /// (typically CRC plus sync-word match).
  ///
  /// Consumers building production safety-critical workflows should
  /// usually filter `signals.where((s) => s.passedIntegrityChecks)`.
  final bool passedIntegrityChecks;
}
