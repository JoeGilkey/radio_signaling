// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

import 'dart:typed_data';

import '../../core/decoded_signal.dart';

/// Known MDC-1200 opcode categories.
///
/// MDC-1200 messages are identified by a (opcode, arg) byte pair. This
/// enum names the categories most decoders recognize on conventional
/// analog systems. Less-common opcodes surface as [unknown] with the
/// raw `(opcode, arg)` available on the event.
///
/// ## Reference
///
/// Opcode values are taken from a working production MDC-1200 decoder
/// (the same source that confirmed the CRC parameters). Earlier
/// versions of this enum used values from the AllStarLink wiki, which
/// disagree with on-the-air reality for several opcodes; if you see
/// references elsewhere to e.g. `emergency = 0x06` or
/// `radioCheckAck = 0x64`, those are wrong.
enum Mdc1200Opcode {
  /// PTT-ID: "I'm transmitting." `(op=0x01, arg=0x80 for pre-ID, 0x00 for post-ID)`.
  ///
  /// Sent at the start (pre-ID, `arg=0x80`) or end (post-ID, `arg=0x00`)
  /// of a voice transmission. This is the most common burst on a
  /// busy fire-ground or public-safety channel.
  pttId,

  /// Emergency alarm: panic-button activation from a portable.
  /// `(op=0x00, arg=0x80 or 0x81)`.
  emergency,

  /// Emergency acknowledgement from console. `(op=0x20, arg=NO_ARG)`.
  emergencyAck,

  /// Radio check: console pings a unit to verify reachability.
  /// `(op=0x63, arg=0x85)`.
  radioCheck,

  /// Radio check acknowledgement from the pinged unit.
  /// `(op=0x03, arg=NO_ARG)`.
  radioCheckAck,

  /// Status request from console. `(op=0x22, arg=0x06)`.
  statusRequest,

  /// Status response from a unit. `(op=0x06, arg=NN)` where NN is the
  /// status code set on the radio's dial.
  statusResponse,

  /// Message. `(op=0x07, arg=NN)`.
  message,

  /// Message acknowledgement. `(op=0x23, arg=NO_ARG)`.
  messageAck,

  /// Remote monitor: console activates a unit's microphone covertly.
  /// `(op=0x11, arg=0x8A)`.
  remoteMonitor,

  /// Remote disable ("inhibit"): console disables the radio.
  /// `(op=0x2B, arg=NO_ARG)`.
  ///
  /// **This is the security-sensitive opcode that makes MDC-1200
  /// famously vulnerable** — any decoder can also encode and
  /// transmit, allowing trivial denial-of-service. Decoding it is
  /// fine; transmitting it without authorization is illegal in most
  /// jurisdictions.
  remoteInhibit,

  /// Remote inhibit acknowledgement, or cancel-inhibit.
  /// `(op=0x0B, arg=NO_ARG)` for ack, `(op=0x2B, arg=0x0C)` for cancel.
  remoteInhibitAck,

  /// RTT — Radio Transmission Trouble report. `(op=0x40 or 0x41, arg=0x01)`.
  rtt,

  /// RTT acknowledgement. `(op=0x23, arg=NO_ARG)`.
  rttAck,

  /// First half of a double-packet message. The secondary packet
  /// follows in the same burst. `(op=0x35, arg=0x89)` is the most
  /// common; `(op=0x55, arg=...)` also occurs.
  doublePacket,

  /// Call alert ack expected. `(op=0x83, arg=0x0D)`.
  callAlertAckExpected,

  /// Call alert no ack expected. `(op=0x81, arg=0x0D)`.
  callAlertNoAckExpected,

  /// Call alert acknowledgement. `(op=0xA0, arg=NO_ARG)`.
  callAlertAck,

  /// Selective call (within a double-packet). `(op=0x80 or 0x82, arg=0x89)`.
  selectiveCall,

  /// Anything the decoder didn't recognize. The raw bytes are still
  /// available on [Mdc1200Event.rawBytes] and the `(opcode, arg)`
  /// pair on [Mdc1200Event.rawOpcode] / [Mdc1200Event.rawArg].
  unknown;

  /// Map a raw `(op, arg)` byte pair to a known opcode, or [unknown].
  static Mdc1200Opcode fromBytes(int op, int arg) {
    return switch ((op, arg)) {
      (0x01, _) => Mdc1200Opcode.pttId, // PTT pre/post differ in arg
      (0x00, _) => Mdc1200Opcode.emergency,
      (0x20, _) => Mdc1200Opcode.emergencyAck,
      (0x63, 0x85) => Mdc1200Opcode.radioCheck,
      (0x03, _) => Mdc1200Opcode.radioCheckAck,
      (0x22, 0x06) => Mdc1200Opcode.statusRequest,
      (0x06, _) => Mdc1200Opcode.statusResponse,
      (0x07, _) => Mdc1200Opcode.message,
      (0x23, _) => Mdc1200Opcode.messageAck, // also rttAck; ambiguous
      (0x11, 0x8A) => Mdc1200Opcode.remoteMonitor,
      (0x2B, 0x0C) => Mdc1200Opcode.remoteInhibitAck,
      (0x2B, _) => Mdc1200Opcode.remoteInhibit,
      (0x0B, _) => Mdc1200Opcode.remoteInhibitAck,
      (0x40, _) => Mdc1200Opcode.rtt,
      (0x41, _) => Mdc1200Opcode.rtt,
      (0x35, _) => Mdc1200Opcode.doublePacket,
      (0x55, _) => Mdc1200Opcode.doublePacket,
      (0x83, 0x0D) => Mdc1200Opcode.callAlertAckExpected,
      (0x81, 0x0D) => Mdc1200Opcode.callAlertNoAckExpected,
      (0xA0, _) => Mdc1200Opcode.callAlertAck,
      (0x80, 0x89) => Mdc1200Opcode.selectiveCall,
      (0x82, 0x89) => Mdc1200Opcode.selectiveCall,
      _ => Mdc1200Opcode.unknown,
    };
  }
}

/// A decoded MDC-1200 frame.
///
/// Single-codeword frames (PTT-ID, emergency, status, etc.) carry
/// `(opcode, arg, unitIdHigh, unitIdLow)`. Double-codeword frames
/// (selective call, etc.) carry an additional four bytes in
/// [secondaryBytes].
///
/// ## Quality
///
/// Inherits the [DecodedSignal] convention. For MDC-1200:
///
/// - `quality = 1.0` — sync word matched with 0 bit errors, CRC
///   passed, sliced symbols averaged > 0.8 confidence.
/// - `quality = 0.5–0.9` — sync matched with up to tolerance bit
///   errors, or CRC passed but symbol confidence was marginal.
/// - `quality < 0.5` — sync matched but CRC failed; `passedIntegrityChecks`
///   will be false. Speculative decode.
final class Mdc1200Event extends DecodedSignal {
  /// Constructs an MDC-1200 decoded event. Most callers will receive
  /// these from the [Mdc1200Decoder], not construct them directly.
  Mdc1200Event({
    required this.opcode,
    required this.rawOpcode,
    required this.rawArg,
    required this.unitId,
    required Uint8List rawBytes,
    Uint8List? secondaryBytes,
    required super.streamTime,
    required super.quality,
    required super.passedIntegrityChecks,
  })  : rawBytes = Uint8List.fromList(rawBytes),
        secondaryBytes =
            secondaryBytes != null ? Uint8List.fromList(secondaryBytes) : null,
        super(decoderId: 'mdc1200');

  /// Interpreted opcode. Use [Mdc1200Opcode.unknown] as a signal to
  /// fall back to [rawOpcode] / [rawArg] / [rawBytes].
  final Mdc1200Opcode opcode;

  /// First byte of the primary packet, before interpretation.
  final int rawOpcode;

  /// Second byte of the primary packet (argument).
  final int rawArg;

  /// Unit ID as a 4-digit uppercase hex string (e.g. `"B147"`).
  ///
  /// MDC-1200 unit IDs are 16-bit, conventionally formatted as four
  /// hex digits and spoken/written that way in fleet maps.
  final String unitId;

  /// Primary codeword bytes excluding the CRC: `[opcode, arg, idHi, idLo]`.
  ///
  /// Useful for debugging or for decoders downstream that want to
  /// recognize opcodes not yet enumerated.
  final Uint8List rawBytes;

  /// Secondary codeword bytes for double-codeword frames (selective
  /// calls etc.), or null for single-codeword frames.
  final Uint8List? secondaryBytes;

  @override
  String toString() {
    final extra = secondaryBytes != null
        ? ', secondary=${_hex(secondaryBytes!)}'
        : '';
    return 'Mdc1200Event(${opcode.name}, unit=$unitId, '
        'op=0x${rawOpcode.toRadixString(16).padLeft(2, '0')}, '
        'arg=0x${rawArg.toRadixString(16).padLeft(2, '0')}, '
        'q=${quality.toStringAsFixed(2)}, '
        'integrity=$passedIntegrityChecks$extra)';
  }

  static String _hex(Uint8List bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}
