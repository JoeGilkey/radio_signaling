// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:typed_data';

import 'decoded_signal.dart';
import 'pcm_format.dart';
import 'signal_decoder.dart';

/// Multiplexes one PCM input into many [SignalDecoder] instances and one
/// output [Stream] of [DecodedSignal].
///
/// ## Usage
///
/// ```dart
/// final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
///   ..register(Mdc1200Decoder());
///
/// bus.signals
///     .where((s) => s.passedIntegrityChecks)
///     .listen((s) => print('Decoded: $s'));
///
/// // Then in your audio callback:
/// bus.pushFloat32(samples);
/// ```
///
/// ## Backpressure
///
/// The output [signals] stream is a broadcast stream. If a subscriber is
/// slow, events for that subscriber are dropped — they are *not* buffered.
/// Decoded signals are typically small (under 100 bytes) and infrequent
/// (a handful per second under load), so this is rarely a problem in
/// practice. If you need lossless capture, attach a buffering subscriber
/// early and route events from there.
///
/// ## Lifecycle
///
/// Call [dispose] when finished. After [dispose], pushing more samples
/// is a no-op and the signal stream is closed.
///
/// ## Threading
///
/// The bus runs synchronously on whatever isolate calls [pushFloat32] or
/// [pushInt16]. Decoder DSP is cheap at typical baud rates (1200–2400
/// baud against 22050 Hz audio is a single-digit-percent CPU load on
/// modern hardware) so running on the main isolate is fine for typical
/// scanner-app workloads. If you need to offload, run the bus in your
/// own isolate.
final class DecoderBus {
  /// Creates a bus that will route audio in [format] to registered
  /// decoders.
  DecoderBus({required this.format}) : _signals = StreamController.broadcast();

  /// The PCM format expected on input.
  ///
  /// Pushing samples in a different format produces undefined results —
  /// the bus does not resample.
  final PcmFormat format;

  final List<SignalDecoder> _decoders = <SignalDecoder>[];
  final StreamController<DecodedSignal> _signals;

  // Track stream position across pushes so decoders can report
  // streamTime accurately.
  int _samplesPushed = 0;
  bool _disposed = false;

  /// All decoded signals from all registered decoders, in the order
  /// they were emitted.
  ///
  /// This is a broadcast stream; multiple listeners are supported.
  Stream<DecodedSignal> get signals => _signals.stream;

  /// All currently registered decoders. Read-only view; modify via
  /// [register] / [unregister].
  List<SignalDecoder> get decoders => List.unmodifiable(_decoders);

  /// Registers [decoder] with the bus.
  ///
  /// Throws [ArgumentError] if [decoder] does not accept the bus's
  /// [format]. Throws [StateError] if the bus is disposed.
  void register(SignalDecoder decoder) {
    if (_disposed) {
      throw StateError('Cannot register on a disposed DecoderBus');
    }
    if (!decoder.accepts(format)) {
      throw ArgumentError.value(
        decoder,
        'decoder',
        'does not accept format $format; '
            'decoder prefers ${decoder.preferredFormat}',
      );
    }
    _decoders.add(decoder);
  }

  /// Removes [decoder] from the bus. Returns true if it was registered.
  ///
  /// The decoder's [SignalDecoder.reset] is called on removal.
  bool unregister(SignalDecoder decoder) {
    final removed = _decoders.remove(decoder);
    if (removed) decoder.reset();
    return removed;
  }

  /// Pushes float PCM samples in -1.0..1.0 to all decoders.
  ///
  /// Sample chunks may be of any size, including empty. The bus does not
  /// copy the buffer; decoders are required not to retain references.
  ///
  /// No-op if the bus is disposed.
  void pushFloat32(List<double> samples) {
    if (_disposed || samples.isEmpty) return;
    final start = _streamPosition(_samplesPushed);
    _samplesPushed += samples.length;

    for (final decoder in _decoders) {
      decoder.processSamples(
        samples,
        streamPositionStart: start,
        emit: _emit,
      );
    }
  }

  /// Pushes Int16 PCM samples to all decoders, normalizing to float
  /// in -1.0..1.0 internally.
  ///
  /// Convenience for sources that produce 16-bit linear PCM. Allocates a
  /// `Float32List` of the same length on each call; if you call this in
  /// a tight loop with large buffers, prefer your own pre-allocated
  /// conversion buffer and [pushFloat32].
  void pushInt16(Int16List samples) {
    if (_disposed || samples.isEmpty) return;
    final float = Float32List(samples.length);
    // 32768 normalizes the negative range exactly; positive saturates at
    // 32767/32768 = 0.99996... which is fine for decoding.
    const inv = 1.0 / 32768.0;
    for (var i = 0; i < samples.length; i++) {
      float[i] = samples[i] * inv;
    }
    pushFloat32(float);
  }

  /// Resets all decoders. Use after a stream discontinuity (gap, codec
  /// reset, station change) to prevent stale partial-frame state from
  /// causing false decodes in the next burst.
  ///
  /// Does NOT reset the bus's stream-position counter; decode timestamps
  /// remain monotonic across resets.
  void resetDecoders() {
    for (final decoder in _decoders) {
      decoder.reset();
    }
  }

  /// Closes the bus and the [signals] stream. After dispose, [pushFloat32]
  /// and [pushInt16] are no-ops and no further events will be emitted.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _decoders.clear();
    await _signals.close();
  }

  Duration _streamPosition(int sampleIndex) {
    // Use microseconds for sub-millisecond precision at typical rates.
    final us = (sampleIndex * 1000000) ~/ format.sampleRate;
    return Duration(microseconds: us);
  }

  void _emit(DecodedSignal signal) {
    if (_disposed) return;
    _signals.add(signal);
  }
}
