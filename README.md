# radio_signaling

[![pub package](https://img.shields.io/pub/v/radio_signaling.svg)](https://pub.dev/packages/radio_signaling)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Pure-Dart decoders for public-safety radio signaling protocols from PCM
audio. No FFI, no native code, no audio capture, no playback. You push
mono PCM into a `DecoderBus`; it emits a stream of decoded events.

> **v0.2 status**: the MDC-1200 decoder implements the full
> on-the-air codeword layout (16×7 block de-interleaver, 112-bit
> codewords, LSB-first packing, verified CRC parameters). The new
> TPS detector (Motorola TPS / P25 Phase 1 control-channel bursts
> over analog FM) detects P25 frame syncs and partially decodes
> the NID for NAC and DUID. Neither decoder has yet been validated
> against real off-air audio — synthetic round-trip and protocol
> semantics are verified, but real-world success rate is unknown
> until field captures are tested. The CRC parameters and BCH
> generator polynomial are both verified against independent
> reference computations.

## Status

| Protocol     | Status | Notes                                                                |
| ------------ | ------ | -------------------------------------------------------------------- |
| MDC-1200     | v0.1   | Full protocol layout; awaiting real-audio validation.                |
| TPS / P25 Phase 1 | v0.2 detect-only | Frame sync + NID (NAC, DUID, integrity); no payload yet. |
| Fireground   | stub   | API committed; implementation pending future version.                |
| DTMF         | —      | Future.                                                              |
| Two-tone seq | —      | Future.                                                              |

## Install

```yaml
dependencies:
  radio_signaling: ^0.2.0
```

## Quickstart

```dart
import 'package:radio_signaling/radio_signaling.dart';

void main() {
  final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
    ..register(Mdc1200Decoder());

  bus.signals
      .where((s) => s.passedIntegrityChecks)
      .listen((s) {
        if (s is Mdc1200Event) {
          print('Unit ${s.unitId} opcode=${s.opcode.name} '
                'at ${s.streamTime.inMilliseconds}ms');
        }
      });

  // Then feed PCM from wherever you get audio:
  //   bus.pushFloat32(samples);
  //   bus.pushInt16(int16Samples);
}
```

The bus is decoder-agnostic. Register multiple decoders on the same
bus and they all see the same audio:

```dart
final bus = DecoderBus(format: PcmFormat.pcm22050Mono)
  ..register(Mdc1200Decoder())
  ..register(FiregroundDecoder()); // no-op in v0.1; harmless to register
```

### TPS / P25 Phase 1 detection (v0.2)

For Motorola TPS bursts (P25 Phase 1 data bursts over an analog FM
channel, as used by FDNY and many other fireground systems):

```dart
import 'package:radio_signaling/radio_signaling.dart';

void main() {
  // TPS uses 4800-baud C4FM. Default 48 kHz audio gives a comfortable
  // 10 samples per symbol; 22050 Hz would be marginal.
  final bus = DecoderBus(format: PcmFormat.pcm48000Mono)
    ..register(TpsDetector());

  bus.signals.listen((s) {
    if (s is TpsBurstEvent && s.passedIntegrityChecks) {
      print('TPS burst: NAC=0x${s.nac?.toRadixString(16)} '
            'type=${s.dataUnitType?.name} '
            'at ${s.streamTime.inMilliseconds}ms');
    }
  });

  // Feed audio:
  //   bus.pushFloat32(samples);
}
```

The detector reports the NAC (Network Access Code, 12 bits) and the
data-unit type (TSBK, HDU, LDU, etc.) from the NID. v0.2 does *not*
extract the 7-digit unit ID or emergency flag from the payload — that
requires the full P25 decoder planned for v0.3.

## What it's for, and what it's not

**For**: building a Flutter or Dart application that consumes scanner
audio (from a file, from a stream, from a microphone, from wherever)
and wants to surface decoded radio signaling events without pulling in
GPL dependencies or shelling out to a native binary.

**Not for**: capturing audio from devices (use `record` or
`flutter_sound`), playing audio (use `just_audio`), fetching streams
over HTTP (use `http` or the audio-player packages), or full
trunked-control-channel decoding for P25, DMR, NXDN — those are
much larger projects than this package.

P25 *detection-and-NID* is in scope as of v0.2 (see TPS section
below); full P25 voice/data decoding remains out of scope and would
warrant its own package.

## Why MDC-1200 first

Because it's still in widespread use on conventional analog public-
safety channels, the protocol is documented in public reverse-
engineering work, and a useful subset (PTT-ID, emergency, status)
gives a scanner UI most of what users want from "decode the data
bursts I keep hearing." Patents have expired; there are no royalty
concerns.

## Why not just port multimon-ng

`multimon-ng` is GPL. This package is MIT. We can't translate GPL
code, not even loosely. All DSP in this package is written from
first principles with reference to public algorithm descriptions
(Goertzel 1958, Mueller-Müller 1976, Ross Williams 1993 for the CRC)
and public protocol reverse-engineering notes (BatLabs forums,
AllStarLink wiki, the Motorola patents listed below).

## v0.1 honest assessment

The MDC-1200 decoder in v0.1 will:

- Lock onto the symbol clock during the preamble of a clean burst.
- Detect the 40-bit sync word with configurable bit-error tolerance
  (default 5 bits, matching a working production decoder).
- Recover the differentially-encoded payload bits.
- De-interleave the 112-bit codeword (16×7 block).
- Validate the CRC over the 4-byte primary data + 16-bit CRC.
- Handle double-packet frames (e.g. selective call) by collecting
  the secondary codeword inline.
- Emit `Mdc1200Event` with decoded opcode, unit ID, raw bytes, and
  quality.

The MDC-1200 decoder in v0.1 will **not**:

- Recover from burst errors via the inner block code. Real Motorola
  receivers use 64 bits of redundancy per codeword to correct
  single-bit errors. This decoder discards those bits and relies on
  CRC alone. Marginal-SNR captures that a real radio would decode
  may fail CRC here.
- Apply FM de-emphasis. If your input audio is from a raw FM
  discriminator, results may vary.

If you're evaluating this package for production scanner-decoding
today, the answer is "v0.1 should work on clean audio but has not
been validated against real captures yet; track v0.2 for inner-code
error correction." If you're building infrastructure that will
eventually decode MDC-1200 and want the API stable now so you can
keep building, this is for you.

## Architecture

```
                 ┌────────────────────────────┐
   PCM samples ─►│ DecoderBus                 │
                 │  ┌─────────┐  ┌──────────┐ │
                 │  │ Mdc1200 │  │Fireground│ │  ... more decoders
                 │  │ Decoder │  │ Decoder  │ │      added over time
                 │  └────┬────┘  └────┬─────┘ │
                 │       └───────┬────┘       │
                 └───────────────┼────────────┘
                                 ▼
                       Stream<DecodedSignal>
```

Each decoder is a `SignalDecoder` — a stateful streaming object that
consumes PCM and emits `DecodedSignal` subclasses. Decoders are
chunk-size agnostic and reset-safe.

Inside `Mdc1200Decoder` (Goertzel demodulator path):

```
PCM ─► FskSymbolSlicer ─► raw bits ─► (differential decode) ─► data bits
       (Goertzel x2)                                              │
                                                                  ▼
                                                          SyncWordDetector
                                                                  │
                                                                  ▼
                                                    112-bit codeword buffer
                                                                  │
                                                                  ▼
                                                      Mdc1200Interleaver
                                                       (16×7 de-interleave)
                                                                  │
                                                                  ▼
                                                      CRC-16 verification
                                                                  │
                                                                  ▼
                                                          Mdc1200Event
```

A second demodulator path, `Mdc1200Demodulator.multiPhase`, is
exposed in the API. It runs five independent demod pipelines at
staggered phase offsets — each phase has its own sync detector,
codeword buffer, and CRC check. Whichever phase aligns with the
transmitted symbol clock emits the event; the others produce noise
that never matches sync.

The multi-phase demod is a verbatim port of a working production C#
decoder that targets 8000 Hz real off-air audio. **On this package's
clean synthesizer output it currently produces an incorrect bit
pattern**, and its integration test is `skip`-marked pending
validation against captured Motorola bursts. The API is exposed for
experimentation; use `Mdc1200Demodulator.goertzel` (the default) for
anything you depend on.

## Testing

The package ships a synthesizer in a separate import for unit tests:

```dart
import 'package:radio_signaling/tools.dart';

final pcm = Mdc1200Synthesizer.ptt(unitId: 0xB147);
// Now feed pcm into your DecoderBus and assert on what comes out.
```

The synthesizer produces full 112-bit interleaved MDC-1200 codewords
matching the on-the-air protocol layout. The 64 bits of inner-code
redundancy per codeword are synthesized as zeros (real radios fill
these with parity bits; the decoder discards them either way).

## Platforms

Pure Dart. Works on:

- Flutter for iOS, iPadOS, macOS, Android, Windows, Linux, web
- Dart VM (server, CLI)
- Compiled `dart2js` and `dart2wasm`

## References

The protocol-specific details in this package were compiled from:

- *MDC-1200* — Wikipedia: <https://en.wikipedia.org/wiki/MDC-1200>
- *MDC-1200 Signalling* — BatLabs reverse-engineering notes:
  <https://www.batlabs.com/mdc1200.html>
- *MDC-1200* — AllStarLink wiki:
  <https://wiki.allstarlink.org/wiki/MDC-1200>
- US patents 4,457,005, 4,517,561, 4,590,473, 4,517,669 (Motorola)
- Shu Lin, *An Introduction to Error Correcting Codes*,
  Prentice-Hall 1970 (referenced in the patents)

DSP algorithms:

- Goertzel, G. (1958). "An Algorithm for the Evaluation of Finite
  Trigonometric Series." *American Mathematical Monthly* 65(1).
- Mueller, K. and Müller, M. (1976). "Timing Recovery in Digital
  Synchronous Data Receivers." *IEEE Trans. Communications* 24(5).
- Williams, R. N. (1993). "A Painless Guide to CRC Error Detection
  Algorithms."

## Contributing

Pull requests welcome. Two strong preferences:

1. **No GPL code, ever.** Not even as a reference to "translate
   loosely." All algorithms must come from non-GPL sources (public
   spec, paper, patent, MIT/BSD/Apache code, or independent
   reverse-engineering with documented sources).
2. **Honest scope statements in PR descriptions.** If you're adding
   a decoder, state clearly what it decodes and what it doesn't.

## License

MIT — see [LICENSE](LICENSE).
