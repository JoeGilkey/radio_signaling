// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import '../../core/decoded_signal.dart';

/// P25 Phase 1 Data Unit IDs.
///
/// Every P25 frame includes a 4-bit Data Unit ID in the NID,
/// identifying the type of frame that follows the NID. Defined in
/// TIA-102.BAAA.
enum P25DataUnitType {
  /// Header Data Unit. Marks the start of a voice transmission.
  /// `DUID = 0x0`.
  hdu,

  /// Terminator Data Unit without Link Control. Marks the end of a
  /// voice transmission. `DUID = 0x3`.
  tduWithoutLc,

  /// Logical Data Unit 1: first half of an IMBE voice frame.
  /// `DUID = 0x5`.
  ldu1,

  /// Logical Data Unit 2: second half of an IMBE voice frame.
  /// `DUID = 0xA`.
  ldu2,

  /// Trunking Signaling Block. Carries control-channel messages
  /// (group call grant, unit registration, etc.). On a P25 control
  /// channel, this is the most common frame type. `DUID = 0x7`.
  tsbk,

  /// Packet Data Unit. Carries data messages. `DUID = 0xC`.
  pdu,

  /// Terminator Data Unit with Link Control. `DUID = 0xF`.
  tduWithLc,

  /// Any DUID not listed above.
  unknown;

  /// Map a 4-bit DUID to the corresponding enum value.
  static P25DataUnitType fromDuid(int duid) {
    return switch (duid & 0xF) {
      0x0 => P25DataUnitType.hdu,
      0x3 => P25DataUnitType.tduWithoutLc,
      0x5 => P25DataUnitType.ldu1,
      0x7 => P25DataUnitType.tsbk,
      0xA => P25DataUnitType.ldu2,
      0xC => P25DataUnitType.pdu,
      0xF => P25DataUnitType.tduWithLc,
      _ => P25DataUnitType.unknown,
    };
  }
}

/// A detected TPS (Motorola Tactical Public Safety) / P25 burst.
///
/// This event is emitted whenever a P25 frame sync pattern is detected
/// in the audio. Detection works via cross-correlation against a
/// precomputed frame-sync template and is validated against real
/// off-air FDNY audio.
///
/// When the decoder has enough audio (preamble + sync + 32 NID dibits),
/// it also attempts to recover the 64-bit NID via a maximum-likelihood
/// search over all 65,536 valid BCH(63,16) codewords, using a pulse
/// shape learned from the preamble and sync regions of the same burst.
///
/// ## When NID fields populate
///
/// - [nac], [duid], and [dataUnitType] are populated whenever the
///   decoder runs to completion (preamble fit r > 0.4 and enough
///   samples buffered). They carry the decoder's **best-guess**
///   codeword.
/// - [nidIntegrityOk] is true only when the decoder's confidence
///   exceeds a calibrated reliability threshold (relative gap to the
///   runner-up codeword > 13%, derived empirically from a synthetic-
///   MP3 noise sweep). When true, decode error rate is at or near
///   zero. When false, [nac]/[duid] are best-guesses that may be
///   incorrect — the caller should not display them without a
///   visible "low confidence" indicator.
///
/// In practice, on uncompressed discriminator-tap audio,
/// [nidIntegrityOk] is true and the NAC/DUID are reliable. On
/// heavily-impaired audio (such as the MP3-derived fixtures bundled
/// with the package), [nidIntegrityOk] is false and the populated
/// NAC/DUID are unreliable best-guesses.
///
/// ## What always populates
///
/// - [streamTime]: when the sync was detected.
/// - [correlationStrength]: a normalized correlation in `[0, 1]`.
///   Real off-air bursts peak around 0.55-0.70; clean synthesized
///   bursts peak at 0.95+.
/// - [invertedPolarity]: whether the audio polarity is inverted
///   (some signal paths swap mark/space at the discriminator).
///
/// ## Why "TPS" naming
///
/// On FDNY's fireground, this burst is universally called "TPS"
/// (Motorola's marketing name for "P25 signaling over an analog
/// channel"). Harris radios call the equivalent feature "Enhanced
/// ID." The wire format is generic P25 Phase 1, so the same detector
/// will fire on any P25 signal arriving at the audio input — it
/// can't distinguish TPS-specific bursts from, say, a P25 voice
/// channel's HDU. The DUID, when decoded, identifies the frame type.
final class TpsBurstEvent extends DecodedSignal {
  /// Construct a TPS burst event.
  TpsBurstEvent({
    required this.nac,
    required this.duid,
    required this.dataUnitType,
    required this.nidIntegrityOk,
    required this.invertedPolarity,
    required this.correlationStrength,
    required super.streamTime,
    required super.quality,
    required super.passedIntegrityChecks,
  }) : super(decoderId: 'tps');

  /// Best-guess 12-bit Network Access Code from the NID, or null if
  /// the decoder didn't have enough audio to attempt decoding.
  /// Trustworthy only when [nidIntegrityOk] is true.
  final int? nac;

  /// Best-guess 4-bit Data Unit ID from the NID, or null if the
  /// decoder didn't run. Trustworthy only when [nidIntegrityOk] is
  /// true.
  final int? duid;

  /// Decoded P25 data unit type, derived from [duid]. Null if the
  /// decoder didn't run.
  final P25DataUnitType? dataUnitType;

  /// Whether the decoder's confidence gap exceeds the empirically-
  /// calibrated reliability threshold (13% relative gap to the
  /// runner-up codeword).
  ///
  /// - When **true**, [nac] and [duid] have been validated against
  ///   noise calibration to be reliable.
  /// - When **false**, [nac] and [duid] may still be populated as
  ///   best-guesses but should not be displayed without a "low
  ///   confidence" indicator — they may be incorrect.
  final bool nidIntegrityOk;

  /// Whether the signal's polarity is inverted relative to the
  /// expected P25 dibit-to-symbol mapping.
  ///
  /// Some signal paths (depending on the FM discriminator) produce
  /// audio where the mark/space tones are swapped. The cross-
  /// correlation detector handles this transparently and reports the
  /// inversion here; consumers usually don't need to care.
  final bool invertedPolarity;

  /// Normalized cross-correlation magnitude at the peak that
  /// triggered this event, in `[0, 1]`.
  ///
  /// Real off-air TPS bursts in our reference captures peak around
  /// 0.55-0.70. Clean synthesized bursts peak at 0.95+. This is the
  /// raw confidence signal for the detection.
  final double correlationStrength;

  @override
  String toString() {
    return 'TpsBurstEvent('
        'corr=${correlationStrength.toStringAsFixed(2)}, '
        'inverted=$invertedPolarity, '
        'q=${quality.toStringAsFixed(2)}'
        ')';
  }
}
