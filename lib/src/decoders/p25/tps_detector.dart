// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/pcm_format.dart';
import '../../core/signal_decoder.dart';
import '../../dsp/c4fm_symbol_slicer.dart' show P25FrameSync;
import 'p25_nid_decoder.dart';
import 'tps_event.dart';

/// Detector for Motorola TPS (Tactical Public Safety) bursts, also
/// known as P25 Phase 1 data bursts over an analog FM channel.
///
/// # What it does
///
/// Listens to PCM audio and emits [TpsBurstEvent] every time a P25
/// frame sync (`0x5575F5FF77FF`, 48 bits = 24 C4FM dibits) is detected
/// in the audio.
///
/// Detection works via **sliding normalized cross-correlation** of the
/// incoming audio against a precomputed sync template (rectangular
/// pulses at the expected P25 symbol levels). When the absolute
/// correlation exceeds [correlationThreshold] and is a local maximum,
/// the detector emits a [TpsBurstEvent].
///
/// # What it does NOT do (v0.3.x)
///
/// **TPS support in v0.3.x is detection-only.** Specifically:
///
/// - The 12-bit NAC and 4-bit DUID **are not extracted**. Both
///   [TpsBurstEvent.nac] and [TpsBurstEvent.duid] are reported as
///   `null`.
/// - [TpsBurstEvent.nidIntegrityOk] is always `false` and
///   [TpsBurstEvent.passedIntegrityChecks] is `false`.
/// - The 7-digit unit ID and emergency-button flag (the actual
///   useful payload in a TPS burst) is **not** decoded.
///
/// Why this scope: real off-air P25 audio at an analog FM
/// discriminator output goes through significant pulse-shaping plus
/// AC coupling, and recovering individual symbol values from this
/// audio requires a full P25 receiver chain — root-raised-cosine
/// matched filter, symbol-clock recovery (Gardner or
/// Mueller-Müller), and BCH(63,16) error correction
/// (Berlekamp-Massey). All of that is planned but not implemented in
/// v0.3.x.
///
/// What detection-only gives you: a reliable "P25 burst was heard at
/// time T" event. That's sufficient for fireground-accountability
/// signaling ("an emergency button was pressed somewhere on this
/// channel"), for triggering downstream voice-channel processing, and
/// for general signaling-aware applications. Full NID + payload
/// decode is on the roadmap as v0.4.
///
/// # Algorithm details
///
/// The cross-correlation template is a 240-sample rectangular-pulse
/// rendering of the P25 frame sync at 48 kHz / 4800 baud (10 samples
/// per symbol × 24 dibits). The template is zero-mean and
/// unit-norm.
///
/// At each input sample, the detector slides a window of the same
/// length, computes the mean-removed normalized correlation, and
/// tracks whether the |correlation| has exceeded the threshold. When
/// the correlation peaks (no higher value seen for [holdoffSamples]
/// since the peak), the event is emitted with the peak's correlation
/// magnitude as the quality score.
///
/// Polarity (sign of correlation) is reported in
/// [TpsBurstEvent.invertedPolarity]: positive correlation =
/// non-inverted signal, negative = mark/space swapped at the
/// discriminator.
///
/// # Known limitations
///
/// - **Tail-end bursts may not be reported.** Peak detection requires
///   a cooldown period after the peak before the event is committed.
///   If the stream ends before that cooldown elapses, the burst is
///   silently dropped. In practice, real off-air audio always has
///   tail silence or noise after a TPS burst, but it's worth knowing
///   about for synthetic test streams.
final class TpsDetector implements SignalDecoder {
  /// Construct a TPS detector.
  ///
  /// [format] specifies the expected audio format. Default 48 kHz
  /// mono gives 10 samples per C4FM symbol (the recommended rate).
  ///
  /// [correlationThreshold] is the absolute-normalized-correlation
  /// value above which a sync match is considered. Default 0.55 was
  /// empirically chosen against real off-air FDNY captures: the
  /// canonical Motorola TPS reference burst peaks at +0.676, and
  /// real FDNY voice + double-burst audio peaks around 0.55-0.60.
  /// Lower values catch noisier captures but increase false positives;
  /// higher values miss marginal SNR. Values in `[0.5, 0.65]` are
  /// reasonable.
  ///
  /// [holdoffSamples] sets the cooldown after a detection: this many
  /// samples must elapse with no higher correlation before a peak is
  /// committed. Default (template length / 2) prevents detecting the
  /// same burst multiple times at adjacent sample offsets.
  TpsDetector({
    PcmFormat format = PcmFormat.pcm48000Mono,
    this.correlationThreshold = defaultCorrelationThreshold,
    int? holdoffSamples,
  })  : _format = format,
        _template = _buildSyncTemplate(format.sampleRate),
        _holdoffSamples =
            holdoffSamples ?? (_buildSyncTemplate(format.sampleRate).length ~/ 2) {
    assert(correlationThreshold > 0.0 && correlationThreshold <= 1.0,
        'correlationThreshold must be in (0, 1]',);
    // We need enough buffer for: preamble lookback (30 syms, for NID
    // phase/scale fit) + sync (24 syms) + NID (32 syms) + slack.
    // The flush condition fires when we have sync + NID + 8 dibits of
    // slack buffered, so at that moment the oldest sample in the ring
    // is at (sync_start + 64*sps) - bufferSize. We need that to be
    // ≤ sync_start - 30*sps, i.e. bufferSize ≥ 94*sps. Use 105*sps
    // for safety margin.
    final sps = format.sampleRate ~/ 4800;
    _ringBufferSize = 105 * sps;
    _ringBuffer = Float32List(_ringBufferSize);
  }

  /// Recommended default for [correlationThreshold]: 0.55.
  static const double defaultCorrelationThreshold = 0.55;

  /// Correlation threshold below which sync matches are ignored.
  final double correlationThreshold;

  final PcmFormat _format;
  final Float32List _template;
  final int _holdoffSamples;

  /// Capacity of the ring buffer, in samples. Large enough to span
  /// preamble + sync + NID.
  late final int _ringBufferSize;

  /// Ring buffer holding the most recent samples. Size is set by
  /// [_ringBufferSize] to cover preamble + sync + NID + slack.
  late final Float32List _ringBuffer;
  int _ringWrite = 0;
  int _samplesBuffered = 0;

  /// Total samples consumed since reset (for stream-time tracking).
  int _samplesConsumed = 0;

  /// Stream time at the start of the current batch.
  Duration _batchStartTime = Duration.zero;
  int _batchSampleStart = 0;

  // Peak-tracking state. We detect a peak by waiting until no higher
  // |correlation| has been seen for [_holdoffSamples] samples.
  bool _hasCandidate = false;
  double _candidateCorr = 0.0;
  int _candidateSampleIndex = 0;
  int _samplesSincePeak = 0;

  /// Queue of bursts awaiting NID decode. Each entry holds the
  /// absolute sample index of the sync start and the correlation
  /// magnitude/sign from detection. We wait until enough post-sync
  /// samples have arrived (32 NID dibits + slack), then run NID decode
  /// and emit the event.
  final List<_PendingBurst> _pending = <_PendingBurst>[];

  SignalEmitter? _activeEmit;

  @override
  String get decoderId => 'tps';

  @override
  PcmFormat get preferredFormat => _format;

  @override
  bool accepts(PcmFormat format) {
    // Need at least 4× the C4FM symbol rate (4800 baud) for the
    // template to make sense. The recommended rate is 48 kHz; lower
    // rates work but quality degrades.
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
    _batchSampleStart = _samplesConsumed;

    final templateLen = _template.length;

    for (var i = 0; i < samples.length; i++) {
      // Push new sample into the ring buffer.
      _ringBuffer[_ringWrite] = samples[i].toDouble();
      _ringWrite = (_ringWrite + 1) % _ringBufferSize;
      if (_samplesBuffered < _ringBufferSize) {
        _samplesBuffered++;
      }
      _samplesConsumed++;

      // Once we have at least templateLen samples buffered, run sync
      // correlation on the most-recent templateLen samples.
      if (_samplesBuffered >= templateLen) {
        final corr = _computeCorrelation();
        _processCorrelation(corr);
      }

      // Check whether any pending bursts now have enough post-sync data
      // for NID decode.
      _flushReadyPendingBursts();
    }

    _activeEmit = null;
  }

  /// Compute the mean-removed normalized correlation of the most recent
  /// [_template.length] ring-buffer samples against the sync template.
  ///
  /// Returns a value in `[-1, +1]` where `+1` means perfect match,
  /// `-1` means perfect inverted match, and `0` means uncorrelated.
  double _computeCorrelation() {
    final templateLen = _template.length;

    // The most recent `templateLen` samples occupy ring indices
    // [(_ringWrite - templateLen) mod ringBufferSize, _ringWrite).
    // Walk that range in chronological order.
    final startIdx =
        (_ringWrite - templateLen + _ringBufferSize) % _ringBufferSize;

    // Compute window mean.
    var sum = 0.0;
    var ri = startIdx;
    for (var k = 0; k < templateLen; k++) {
      sum += _ringBuffer[ri];
      ri = (ri + 1) % _ringBufferSize;
    }
    final mean = sum / templateLen;

    // Compute window L2 norm (after mean removal) and dot product with
    // template (template is already zero-mean, unit-norm).
    var dot = 0.0;
    var normSq = 0.0;
    ri = startIdx;
    for (var k = 0; k < templateLen; k++) {
      final v = _ringBuffer[ri] - mean;
      dot += _template[k] * v;
      normSq += v * v;
      ri = (ri + 1) % _ringBufferSize;
    }
    final norm = math.sqrt(normSq) + 1e-12;
    return dot / norm;
  }

  /// Process one correlation value. Emits an event when a local
  /// maximum above threshold is committed.
  void _processCorrelation(double corr) {
    final absCorr = corr.abs();

    if (!_hasCandidate) {
      // No active candidate. Start one if we're over threshold.
      if (absCorr >= correlationThreshold) {
        _hasCandidate = true;
        _candidateCorr = corr;
        // The correlation just computed corresponds to the window
        // whose OLDEST sample is at the current ring position. That
        // sample was inserted (_template.length - 1) consumed-samples
        // ago.
        _candidateSampleIndex = _samplesConsumed - _template.length;
        _samplesSincePeak = 0;
      }
    } else {
      // We have a candidate. Is this correlation higher?
      if (absCorr > _candidateCorr.abs()) {
        // New peak. Update candidate, reset cooldown.
        _candidateCorr = corr;
        _candidateSampleIndex = _samplesConsumed - _template.length;
        _samplesSincePeak = 0;
      } else {
        _samplesSincePeak++;
        if (_samplesSincePeak >= _holdoffSamples) {
          // Peak has cooled off. Queue it for NID decode (which has to
          // wait for 32 more dibits of audio after the sync).
          _pending.add(
            _PendingBurst(
              syncStartIndex: _candidateSampleIndex,
              correlation: _candidateCorr,
            ),
          );
          _hasCandidate = false;
          _samplesSincePeak = 0;
        }
      }
    }
  }

  /// Number of samples occupied by 32 NID dibits at the configured
  /// sample rate, plus a slack of 8 dibits for safety.
  int get _nidWindowSamples {
    final sps = _format.sampleRate ~/ 4800;
    return (32 + 8) * sps;
  }

  /// Check each pending burst: if enough post-sync samples have arrived
  /// to cover the NID region, run NID decode and emit.
  void _flushReadyPendingBursts() {
    if (_pending.isEmpty) return;
    final emit = _activeEmit;
    if (emit == null) return;

    // We can flush a pending burst once _samplesConsumed has caught up
    // to syncStartIndex + 24*sps + _nidWindowSamples (i.e., we've seen
    // the sync plus the NID region plus slack).
    final sps = _format.sampleRate ~/ 4800;
    final syncLen = 24 * sps;

    while (_pending.isNotEmpty) {
      final pb = _pending.first;
      final required =
          pb.syncStartIndex + syncLen + _nidWindowSamples;
      if (_samplesConsumed < required) {
        // Not ready yet (and no later pending burst can be earlier).
        break;
      }
      // Also need the sync_start sample itself to still be in the ring
      // buffer; otherwise we can't snapshot the window.
      final oldestBufferedSampleIndex =
          _samplesConsumed - _samplesBuffered;
      // We need at least _preambleLookback samples BEFORE sync start.
      final preambleLookback = _preambleLookbackSamples;
      final earliestNeeded = pb.syncStartIndex - preambleLookback;
      if (earliestNeeded < oldestBufferedSampleIndex) {
        // Lost the preamble context — can't fit phase. Fall back to
        // detection-only event.
        _emitBurstDetectionOnly(pb);
        _pending.removeAt(0);
        continue;
      }

      // Snapshot the relevant window from the ring buffer.
      final window = _snapshotWindow(
        firstSampleIndex: earliestNeeded,
        length: preambleLookback + syncLen + _nidWindowSamples,
      );
      if (window == null) {
        _emitBurstDetectionOnly(pb);
        _pending.removeAt(0);
        continue;
      }
      // sync starts at offset = preambleLookback within the window
      final nidResult = P25NidDecoder.decode(
        audio: window,
        syncStart: preambleLookback,
        samplesPerSymbol: sps,
        syncInverted: pb.correlation < 0,
      );
      _emitBurstWithNid(pb, nidResult);
      _pending.removeAt(0);
    }
  }

  /// Number of samples of preamble we want to look back for phase fit.
  /// At 30 dibits * sps, this is the preamble training span.
  int get _preambleLookbackSamples =>
      30 * (_format.sampleRate ~/ 4800);

  /// Extract a contiguous slice of audio from the ring buffer covering
  /// `[firstSampleIndex, firstSampleIndex + length)`. Returns null if
  /// the requested range is not fully contained in the buffer.
  Float32List? _snapshotWindow({
    required int firstSampleIndex,
    required int length,
  }) {
    final oldest = _samplesConsumed - _samplesBuffered;
    if (firstSampleIndex < oldest) return null;
    if (firstSampleIndex + length > _samplesConsumed) return null;
    // Where is firstSampleIndex in the ring buffer?
    // The sample most recently written is at (_ringWrite - 1).
    // That sample's absolute index is _samplesConsumed - 1.
    // So sample at absolute index k is at ring-index:
    //   ((k - (_samplesConsumed - 1)) + (_ringWrite - 1)) mod ringBufferSize
    //   = (k - _samplesConsumed + _ringWrite) mod ringBufferSize
    final out = Float32List(length);
    for (var i = 0; i < length; i++) {
      final absIdx = firstSampleIndex + i;
      final ringIdx =
          (absIdx - _samplesConsumed + _ringWrite + _ringBufferSize) %
              _ringBufferSize;
      out[i] = _ringBuffer[ringIdx];
    }
    return out;
  }

  /// Emit a TpsBurstEvent for [pb] without any NID fields (decode
  /// was not possible).
  void _emitBurstDetectionOnly(_PendingBurst pb) {
    final emit = _activeEmit;
    if (emit == null) return;
    final streamTime = _streamTimeForSample(pb.syncStartIndex);
    final absCorr = pb.correlation.abs().clamp(0.0, 1.0);
    emit(
      TpsBurstEvent(
        nac: null,
        duid: null,
        dataUnitType: null,
        nidIntegrityOk: false,
        invertedPolarity: pb.correlation < 0,
        correlationStrength: absCorr,
        streamTime: streamTime,
        quality: absCorr,
        passedIntegrityChecks: false,
      ),
    );
  }

  /// Emit a TpsBurstEvent for [pb] using NID decode result.
  void _emitBurstWithNid(_PendingBurst pb, P25NidDecodeResult? r) {
    final emit = _activeEmit;
    if (emit == null) return;
    final streamTime = _streamTimeForSample(pb.syncStartIndex);
    final absCorr = pb.correlation.abs().clamp(0.0, 1.0);
    final inverted = pb.correlation < 0;

    if (r == null || r.nac == null) {
      // NID decode failed or BCH couldn't correct. Fall back to
      // detection-only.
      emit(
        TpsBurstEvent(
          nac: null,
          duid: null,
          dataUnitType: null,
          nidIntegrityOk: false,
          invertedPolarity: inverted,
          correlationStrength: absCorr,
          streamTime: streamTime,
          quality: absCorr,
          passedIntegrityChecks: false,
        ),
      );
      return;
    }

    final dataUnitType = P25DataUnitType.fromDuid(r.duid!);
    // Strong integrity = BCH didn't have to correct anything. Otherwise,
    // BCH corrected some errors and the decode is "likely-correct" but
    // not cryptographically guaranteed.
    final strongIntegrity = r.nidIntegrityOk;

    emit(
      TpsBurstEvent(
        nac: r.nac,
        duid: r.duid,
        dataUnitType: dataUnitType,
        nidIntegrityOk: strongIntegrity,
        invertedPolarity: inverted,
        correlationStrength: absCorr,
        streamTime: streamTime,
        quality: absCorr,
        passedIntegrityChecks: strongIntegrity,
      ),
    );
  }

  /// Convert an absolute consumed-sample index to a stream-time
  /// Duration, using the current batch's reference point.
  Duration _streamTimeForSample(int sampleIndex) {
    final relativeSamples = sampleIndex - _batchSampleStart;
    final microsecondsIntoBatch =
        (relativeSamples * 1000000.0 / _format.sampleRate).round();
    return _batchStartTime + Duration(microseconds: microsecondsIntoBatch);
  }

  @override
  void reset() {
    for (var i = 0; i < _ringBuffer.length; i++) {
      _ringBuffer[i] = 0.0;
    }
    _ringWrite = 0;
    _samplesBuffered = 0;
    _samplesConsumed = 0;
    _batchStartTime = Duration.zero;
    _batchSampleStart = 0;
    _hasCandidate = false;
    _candidateCorr = 0.0;
    _candidateSampleIndex = 0;
    _samplesSincePeak = 0;
    _pending.clear();
  }

  /// Build the cross-correlation template for the P25 frame sync at
  /// [sampleRate] Hz, normalized to zero-mean unit-norm.
  static Float32List _buildSyncTemplate(int sampleRate) {
    const symbolRate = 4800;
    final sps = sampleRate / symbolRate;
    final nSamples = (P25FrameSync.patternDibits * sps).round();
    final template = Float32List(nSamples);

    // Per-dibit symbol level: standard P25 mapping
    //   01 → +3, 11 → +1, 10 → -1, 00 → -3
    final levels = _syncDibitLevels();

    for (var i = 0; i < nSamples; i++) {
      final symIdx = (i / sps).floor().clamp(0, levels.length - 1);
      template[i] = levels[symIdx].toDouble();
    }

    // Mean-remove.
    var sum = 0.0;
    for (var i = 0; i < nSamples; i++) {
      sum += template[i];
    }
    final mean = sum / nSamples;
    for (var i = 0; i < nSamples; i++) {
      template[i] -= mean;
    }

    // Unit-norm.
    var normSq = 0.0;
    for (var i = 0; i < nSamples; i++) {
      normSq += template[i] * template[i];
    }
    final norm = math.sqrt(normSq) + 1e-12;
    for (var i = 0; i < nSamples; i++) {
      template[i] = template[i] / norm;
    }

    return template;
  }

  /// Return the 24 expected symbol levels for the P25 frame sync,
  /// computed from the pattern bits per the standard C4FM dibit
  /// mapping `01→+3, 11→+1, 10→-1, 00→-3`.
  static List<int> _syncDibitLevels() {
    const pattern = P25FrameSync.pattern;
    const bits = P25FrameSync.patternBits;
    final result = <int>[];
    for (var i = bits - 2; i >= 0; i -= 2) {
      final dibit = (pattern >> i) & 0x3;
      // Mapping: bits high-low → level
      // 01 (binary, high=0 low=1) → +3
      // 11 → +1
      // 10 → -1
      // 00 → -3
      final level = switch (dibit) {
        0x1 => 3, // 01
        0x3 => 1, // 11
        0x2 => -1, // 10
        _ => -3, // 00
      };
      result.add(level);
    }
    return result;
  }
}

/// Internal record of a sync detection awaiting NID decode.
///
/// Once the sync is committed, we hold it in [TpsDetector._pending] until
/// enough post-sync audio has been buffered (32 NID dibits + slack), then
/// run [P25NidDecoder.decode] and emit the burst event.
final class _PendingBurst {
  const _PendingBurst({
    required this.syncStartIndex,
    required this.correlation,
  });

  /// Absolute consumed-sample index of the first sample of the sync
  /// pattern (i.e., the start of the 24-dibit frame sync).
  final int syncStartIndex;

  /// Signed correlation magnitude at the peak. Sign carries polarity:
  /// negative means the sync matched with inverted symbols.
  final double correlation;
}
