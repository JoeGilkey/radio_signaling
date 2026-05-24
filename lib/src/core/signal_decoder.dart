// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'decoded_signal.dart';
import 'pcm_format.dart';

/// Contract for a streaming protocol decoder.
///
/// A [SignalDecoder] is a long-lived object that consumes mono PCM samples
/// in arbitrary chunks (via [processSamples]) and emits zero-or-more
/// [DecodedSignal] values for each chunk via a [SignalEmitter] callback.
///
/// Decoders are stateful: they hold internal DSP buffers, filter state,
/// bit-clock recovery state, and partial-frame state across calls. A
/// decoder may emit no signals for many chunks and then emit one in a
/// later chunk that contains the trailing CRC bytes.
///
/// Decoders never own their input stream or output stream. The
/// [DecoderBus] wires them together; this class is the unit of
/// composition.
///
/// ## Implementing a decoder
///
/// 1. Override [decoderId] with a stable lowercase string.
/// 2. Override [preferredFormat] with the rate the decoder is tuned for.
/// 3. Implement [processSamples] to consume the buffer and call
///    `emit(signal)` for each successful decode.
/// 4. Implement [reset] to clear all state — called by the bus on stream
///    discontinuities or by tests between cases.
///
/// Decoders MUST be tolerant of:
/// - Arbitrary chunk sizes, including chunks smaller than one symbol.
/// - Long gaps between chunks.
/// - Silence (all-zero samples), DC offset, and clipping.
/// - Sample rate that differs from [preferredFormat] — see [accepts].
abstract interface class SignalDecoder {
  /// Stable identifier for this decoder. See [DecodedSignal.decoderId].
  String get decoderId;

  /// The PCM format this decoder is tuned for.
  ///
  /// The bus will check this against the bus's own format and route only
  /// matching audio. Decoders that can adapt to multiple rates should
  /// override [accepts] to return true for the rates they support.
  PcmFormat get preferredFormat;

  /// Whether this decoder can process audio at [format].
  ///
  /// Default implementation accepts only [preferredFormat] exactly. The
  /// MDC-1200 decoder, for example, supports 8000/22050/44100 Hz and
  /// overrides this.
  bool accepts(PcmFormat format) => format == preferredFormat;

  /// Consume [samples] (mono float PCM in -1.0..1.0) and emit any decodes
  /// to [emit].
  ///
  /// [streamPositionStart] is the offset of [samples][0] from the very
  /// first sample pushed into the bus, used to populate
  /// [DecodedSignal.streamTime].
  ///
  /// The decoder MUST NOT retain a reference to [samples] after this
  /// call returns. Copy out any data it needs to keep.
  void processSamples(
    List<double> samples, {
    required Duration streamPositionStart,
    required SignalEmitter emit,
  });

  /// Clear all internal state. Called by the bus on explicit reset and
  /// by tests between cases.
  void reset();
}

/// Callback type used by decoders to emit decoded signals into the bus.
///
/// The bus wires this to its output stream. Decoders should treat it as
/// fire-and-forget: no return value, no async, no guarantees about
/// subscriber timing.
typedef SignalEmitter = void Function(DecodedSignal signal);
