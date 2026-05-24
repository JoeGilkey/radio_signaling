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
/// In v0.2.0 Phase 1, this event reports **detection only** — i.e.
/// "a P25 frame sync was found in the audio at this point." The
/// burst's NID is partially decoded if the BCH(63,16) syndromes are
/// zero, giving us the NAC and DUID. The actual payload (unit ID,
/// emergency status, etc.) is **not** decoded yet; that requires
/// the full Reed-Solomon + Viterbi decoder coming in v0.3 (Phase 2).
///
/// ## Why "TPS" naming
///
/// On FDNY's fireground, this burst is universally called "TPS"
/// (Motorola's marketing name for "P25 signaling over an analog
/// channel"). Harris radios call the equivalent feature "Enhanced
/// ID." The wire format is generic P25 Phase 1, so the same detector
/// will fire on any P25 signal arriving at the audio input — it
/// can't distinguish TPS-specific bursts from, say, a P25 voice
/// channel's HDU. The [dataUnitType] field helps separate "control"
/// from "voice" bursts.
///
/// For FDNY-style TPS, you typically expect to see [P25DataUnitType.tsbk]
/// or one of the variant control-message types. Voice-channel HDU/LDU
/// frames on a conventional P25 channel will also fire this detector.
final class TpsBurstEvent extends DecodedSignal {
  /// Construct a TPS burst event.
  TpsBurstEvent({
    required this.nac,
    required this.duid,
    required this.dataUnitType,
    required this.nidIntegrityOk,
    required super.streamTime,
    required super.quality,
    required super.passedIntegrityChecks,
  }) : super(decoderId: 'tps');

  /// 12-bit Network Access Code from the NID. `null` if the NID was
  /// too corrupted to extract.
  final int? nac;

  /// 4-bit Data Unit ID from the NID. `null` if the NID was too
  /// corrupted to extract.
  final int? duid;

  /// Decoded P25 data unit type, based on [duid]. May be
  /// [P25DataUnitType.unknown] if the DUID didn't match a known
  /// value, or null if the NID was unrecoverable.
  final P25DataUnitType? dataUnitType;

  /// Whether the BCH(63,16) syndromes on the NID were all zero
  /// (i.e. the NID decoded cleanly without needing error correction).
  ///
  /// In v0.2.0 Phase 1 we don't apply BCH error correction; if this
  /// is `false`, the [nac] and [duid] fields may still be reported
  /// but they're not trustworthy.
  final bool nidIntegrityOk;

  @override
  String toString() {
    final nacStr = nac?.toRadixString(16).toUpperCase().padLeft(3, '0');
    final duidStr = duid?.toRadixString(16).toUpperCase();
    return 'TpsBurstEvent('
        'NAC=0x$nacStr, '
        'DUID=0x$duidStr, '
        'type=${dataUnitType?.name}, '
        'nidOk=$nidIntegrityOk, '
        'q=${quality.toStringAsFixed(2)}'
        ')';
  }
}
