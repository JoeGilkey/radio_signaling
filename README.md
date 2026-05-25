# radio_signaling

[![pub package](https://img.shields.io/pub/v/radio_signaling.svg)](https://pub.dev/packages/radio_signaling)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Pure-Dart decoders for public-safety radio signaling protocols from PCM
audio. No FFI, no native code, no audio capture, no playback. You push
mono PCM into a `DecoderBus`; it emits a stream of decoded events.

> **v0.3 status**: both decoders have been validated against real
> off-air audio captures. The MDC-1200 multi-phase decoder reliably
> decodes 4 reference captures (mixed SNR, multiple radios). The TPS
> detector reliably finds P25 frame syncs in canonical Motorola TPS
> audio and the FDNY "double TPS packet" pattern using cross-
> correlation. **TPS NID extraction (NAC/DUID/payload) is not yet
> implemented** — accurate symbol decoding from FM-discriminator
> audio requires a full P25 receiver chain (RRC matched filter +
> symbol clock recovery + BCH error correction), which is planned
> for v0.4. The MDC-1200 synthesizer no longer round-trips against
> the corrected decoder; that's its own piece of work. See CHANGELOG
> for details.

## Status

| Protocol     | Status | Notes                                                                |
| ------------ | ------ | -------------------------------------------------------------------- |
| MDC-1200     | v0.3   | Multi-phase decoder validated against real off-air audio (4 captures). Synthesizer round-trip currently broken; see CHANGELOG. |
| TPS / P25 Phase 1 | v0.3 detect-only | Cross-correlation sync detection validated against real FDNY audio. **NID extraction (NAC/DUID/payload) not yet implemented** — see CHANGELOG. |
| Fireground   | stub   | API committed; implementation pending future version.                |
| DTMF         | —      | Future.                                                              |
| Two-tone seq | —      | Future.                                                              |

## Install

```yaml
dependencies:
  radio_signaling: ^0.3.0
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

### TPS / P25 Phase 1 detection (v0.3, detect-only)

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
    if (s is TpsBurstEvent) {
      // v0.3 reports detection only — NAC/DUID/payload are not
      // extracted. The detection itself is the useful signal:
      // "a TPS burst happened on this channel at this time."
      print('TPS burst at ${s.streamTime.inMilliseconds}ms '
            '(corr=${s.correlationStrength.toStringAsFixed(2)}, '
            'inverted=${s.invertedPolarity})');
    }
  });

  // Feed audio:
  //   bus.pushFloat32(samples);
}
```

In v0.3 the detector reports detection only — `nac`, `duid`,
`dataUnitType` are always `null`, and `nidIntegrityOk` /
`passedIntegrityChecks` are always `false`. The useful detection
signal is the event existing at all, plus its `correlationStrength`
(typically 0.55-0.70 on real off-air audio, 0.9+ on clean synthesizer
output) and `invertedPolarity` flag.

NID extraction (the 12-bit NAC, 4-bit DUID, and 7-digit unit ID
payload) requires a full P25 receiver chain — root-raised-cosine
matched filter, symbol-clock recovery, BCH(63,16) error correction —
and is planned for v0.4.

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

P25 *frame-sync detection* is in scope as of v0.3 (see TPS section
above); NID decoding is planned for v0.4; full P25 voice/data
decoding remains out of scope and would warrant its own package.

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

Inside `Mdc1200Decoder` (multi-phase demodulator, the default):

```
PCM ─► MultiPhaseFskDemod ─► 5 parallel bit streams
       (5 phases × NLProc)         │
                                   ▼
                          5 × Mdc1200FramingPipeline
                                   │
                            (each pipeline:)
                                   │
                       SyncWordDetector (direct OR inverted)
                                   │
                                   ▼
                         112-bit codeword buffer
                                   │
                                   ▼
                       Mdc1200Interleaver (16×7)
                                   │
                                   ▼
                           CRC-16 verification
                                   │
                                   ▼
                              Mdc1200Event
```

Five independent demod pipelines run at phase offsets of 72° each
across one symbol period. Whichever phase aligns with the transmitted
symbol clock produces coherent bits that pass sync detection and CRC;
the other four produce noise that never matches sync. Each pipeline
also checks for an inverted sync match (some real signal paths flip
demodulator polarity); on an inverted match all subsequent bits are
XORed with 1 before storage.

A second demodulator path, `Mdc1200Demodulator.goertzel`, uses two
Goertzel filters at 1200/1800 Hz with Mueller-Müller-style symbol-
clock recovery. It round-trips against the package's synthesizer
under the old protocol model but doesn't reliably decode real off-air
audio (coherent clock recovery fails to lock on signals with noise
and amplitude variation). Kept available as a fallback for
clean-synthetic test scenarios; not recommended for production.

## Testing

Decoder integration tests use real off-air audio captures stored
under `test/data/`. See `test/data/README.md` for file provenance and
expected decodes per file.

```dart
// From test/decoders/mdc1200_real_audio_test.dart:
final wav = loadTestWav('mdc1200_burst.wav');
final bus = DecoderBus(format: wav.format)
  ..register(Mdc1200Decoder(format: wav.format));
final signals = await _runWithAudio(bus, wav.samples);
// Asserts that unit 6513 PTT-ID(pre) appears among emitted events.
```

The package also ships a synthesizer in a separate import:

```dart
import 'package:radio_signaling/tools.dart';

final pcm = Mdc1200Synthesizer.ptt(unitId: 0xB147);
// Now feed pcm into your DecoderBus and assert on what comes out.
```

The synthesizer produces full 112-bit interleaved MDC-1200 codewords
matching the on-the-air protocol layout. The 64 bits of inner-code
redundancy per codeword are synthesized as zeros (real radios fill
these with parity bits; the decoder discards them either way).

> **Note (v0.3):** The synthesizer does not currently round-trip
> through the decoder. The decoder was rewritten in v0.3 to match a
> working C# reference (and to actually decode real off-air audio);
> the synthesizer still emits audio under the old model. Resolving
> synthesizer fidelity is tracked in CHANGELOG. For decoder
> integration testing, use the real-audio fixtures in `test/data/`.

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
