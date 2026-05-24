// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import '../../core/pcm_format.dart';
import '../../core/signal_decoder.dart';
import '../../dsp/bch_63_16.dart';
import '../../dsp/c4fm_symbol_slicer.dart';
import '../../dsp/sync_detector.dart';
import 'tps_event.dart';

/// Detector for Motorola TPS (Tactical Public Safety) bursts, also
/// known as P25 Phase 1 data bursts over an analog FM channel.
///
/// # What it does
///
/// Listens to PCM audio and emits [TpsBurstEvent] every time it sees
/// a P25 frame sync (`0x5575F5FF77FF`, 48 bits = 24 C4FM dibits)
/// followed by a 64-bit NID. The NID is partially decoded to extract
/// the 12-bit NAC and 4-bit DUID; integrity is checked via the
/// BCH(63,16) syndromes.
///
/// # What it does NOT do (v0.2.0 Phase 1)
///
/// - No actual payload decoding: the bits after the NID (where the
///   unit ID lives in a TPS burst, or where voice/data lives in
///   other P25 frames) are not read.
/// - No matched filter on the C4FM signal: works on rectangular
///   pulses (the synthesizer's output) and should work on clean
///   real audio, but marginal SNR may not decode cleanly.
/// - No symbol-clock recovery: the slicer samples at a fixed offset
///   per symbol period. At 48 kHz with 10 samples per symbol,
///   small clock-drift effects accumulate slowly enough that this
///   isn't an issue over a single burst (~30-50 ms).
/// - No BCH error correction: if the NID has even one bit error,
///   integrity will fail. The event is still emitted but
///   [TpsBurstEvent.nidIntegrityOk] is false.
///
/// # Phase 2 plans
///
/// Phase 2 will add full P25 payload decoding (Reed-Solomon, Viterbi,
/// interleaver), enabling extraction of the 7-digit unit ID and
/// emergency flag that TPS carries. The detector here is intended
/// to be a stepping-stone: the slicer, sync detector, and BCH
/// machinery all carry over directly.
final class TpsDetector implements SignalDecoder {
  /// Construct a TPS detector.
  ///
  /// [format] specifies the expected audio format. Default 48 kHz
  /// mono gives 10 samples per C4FM symbol — a comfortable margin
  /// for the v0.2.0 Phase 1 slicer.
  ///
  /// [syncTolerance] is the bit-error budget for sync matching.
  /// Default 4 (per [P25FrameSync.defaultTolerance]) gives a
  /// false-sync rate of ~5e-10 per bit on uniform random data.
  ///
  /// [symbolPhaseOffset] sets the slicer's initial sampling-instant
  /// phase within the symbol period. With rectangular C4FM pulses,
  /// any value in `[0, 1)` works — the slicer will sample within
  /// the symbol regardless. With shaped pulses (real on-air audio),
  /// the optimal phase is centered in the symbol (around 0.5), but
  /// the default of 0.0 typically works fine for clean signals.
  TpsDetector({
    PcmFormat format = PcmFormat.pcm48000Mono,
    this.syncTolerance = P25FrameSync.defaultTolerance,
    double symbolPhaseOffset = 0.0,
  })  : _format = format,
        _slicer = C4fmSymbolSlicer(
          sampleRate: format.sampleRate,
          phaseOffset: symbolPhaseOffset,
        ),
        _syncDetector = SyncWordDetector(
          pattern: P25FrameSync.pattern,
          patternBits: P25FrameSync.patternBits,
          tolerance: syncTolerance,
        );

  /// Number of bit mismatches tolerated in the 48-bit P25 frame sync.
  final int syncTolerance;

  final PcmFormat _format;
  final C4fmSymbolSlicer _slicer;
  final SyncWordDetector _syncDetector;

  // Framing state.
  _DetectorState _state = _DetectorState.searchingSync;

  // After sync match, we collect 64 NID bits MSB-first as a list.
  // We use a list rather than an integer because 64-bit values
  // don't fit in JS doubles' 53-bit integer precision.
  final List<int> _nidBits = <int>[];

  // Sync match quality (bit errors) of the most recent match. Used
  // to compute the emitted event's quality field.
  int _lastSyncBitErrors = 0;

  // Stream time of the start of the current burst (computed at sync
  // match, which is when the FS *ends* — we approximate the burst
  // start as the time 24 dibits earlier).
  Duration _burstStartTime = Duration.zero;

  // Stream time tracking, per-batch.
  Duration _batchStartTime = Duration.zero;
  double _samplesIntoBatch = 0.0;

  SignalEmitter? _activeEmit;

  @override
  String get decoderId => 'tps';

  @override
  PcmFormat get preferredFormat => _format;

  @override
  bool accepts(PcmFormat format) {
    // Need at least 4× the C4FM symbol rate (4800 baud) for the
    // slicer to make sense.
    return format.sampleRate >= 19200;
  }

  @override
  void processSamples(
    List<double> samples, {
    required Duration streamPositionStart,
    required SignalEmitter emit,
  }) {
    _activeEmit = emit;
    _batchStartTime = streamPositionStart;
    _samplesIntoBatch = 0.0;

    _slicer.process(samples, 0, samples.length, _onDibit);

    _activeEmit = null;
  }

  void _onDibit(int dibit) {
    // Advance stream time by one symbol period.
    _samplesIntoBatch += _format.sampleRate / 4800.0;

    // Each dibit is 2 bits MSB-first.
    final highBit = (dibit >> 1) & 1;
    final lowBit = dibit & 1;
    _processBit(highBit);
    _processBit(lowBit);
  }

  void _processBit(int bit) {
    switch (_state) {
      case _DetectorState.searchingSync:
        final match = _syncDetector.feed(bit);
        if (match != null) {
          _lastSyncBitErrors = match.bitErrors;
          _state = _DetectorState.collectingNid;
          _nidBits.clear();
          // Approximate burst start = current time minus the
          // duration of the 48-bit sync that just landed.
          final syncDuration = Duration(
              microseconds:
                  (48 * 1000000 / 9600).round(),); // 48 bits @ 9600 bps
          final now = _currentStreamTime();
          _burstStartTime = now > syncDuration
              ? now - syncDuration
              : Duration.zero;
        }
      case _DetectorState.collectingNid:
        _nidBits.add(bit);
        if (_nidBits.length >= 64) {
          _emitBurstEvent();
          _resetForNextBurst();
        }
    }
  }

  Duration _currentStreamTime() {
    final usIntoBatch =
        (_samplesIntoBatch * 1000000.0 / _format.sampleRate).round();
    return _batchStartTime + Duration(microseconds: usIntoBatch);
  }

  void _emitBurstEvent() {
    final emit = _activeEmit;
    if (emit == null) return;
    assert(_nidBits.length == 64, 'NID must be exactly 64 bits');

    // The 64-bit NID is laid out as:
    //   bits[0..62] → 63-bit BCH codeword
    //   bits[63]    → overall parity (not used by syndrome check)
    //
    // The BCH syndrome is the LFSR state after streaming the first
    // 63 bits through it. Zero syndrome means the codeword is a
    // valid BCH codeword.
    final codewordBits = _nidBits.sublist(0, 63);
    final syndrome = Bch63_16.computeSyndromeFromBits(codewordBits);
    final nidIntegrityOk = syndrome == 0;

    // Extract data field (first 16 bits of codeword).
    final data16 = Bch63_16.extractDataFromBits(codewordBits);
    final nac = (data16 >> 4) & 0xFFF;
    final duid = data16 & 0xF;
    final dataUnitType = P25DataUnitType.fromDuid(duid);

    // Compute quality:
    //   - sync match quality: (1 - bitErrors/tolerance) maps to 0..0.5
    //   - NID integrity: +0.5 if BCH syndromes are zero
    final syncQuality = syncTolerance > 0
        ? (1.0 - _lastSyncBitErrors / syncTolerance) * 0.5
        : 0.5;
    final nidQualityBoost = nidIntegrityOk ? 0.5 : 0.0;
    final quality = (syncQuality + nidQualityBoost).clamp(0.0, 1.0);

    // Integrity check passes if BCH syndromes are zero. The sync
    // word match itself isn't checked separately — by construction
    // we wouldn't be here if sync hadn't matched within tolerance.
    final passedIntegrity = nidIntegrityOk;

    emit(
      TpsBurstEvent(
        nac: nac,
        duid: duid,
        dataUnitType: dataUnitType,
        nidIntegrityOk: nidIntegrityOk,
        streamTime: _burstStartTime,
        quality: quality,
        passedIntegrityChecks: passedIntegrity,
      ),
    );
  }

  void _resetForNextBurst() {
    _state = _DetectorState.searchingSync;
    _nidBits.clear();
    _syncDetector.reset();
  }

  @override
  void reset() {
    _slicer.reset();
    _syncDetector.reset();
    _resetForNextBurst();
    _samplesIntoBatch = 0.0;
    _batchStartTime = Duration.zero;
    _burstStartTime = Duration.zero;
    _lastSyncBitErrors = 0;
  }
}

enum _DetectorState { searchingSync, collectingNid }
