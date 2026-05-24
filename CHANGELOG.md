# Changelog

All notable changes to this package will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-05-23

Initial release. Pure-Dart, MIT-licensed decoders for public-safety radio
signaling protocols from PCM audio. No FFI, no native code, no audio
capture or playback.

### Added

- `DecoderBus` — multiplexes one PCM input into many decoders and one
  output stream of `DecodedSignal` events.
- `SignalDecoder` interface — the contract every protocol decoder
  implements (stateful streaming, chunk-size agnostic).
- DSP primitives: `GoertzelFilter` for single-frequency tone-energy
  estimation, `FskSymbolSlicer` for binary FSK bit recovery with
  Mueller-Müller-style timing tracking, `SyncWordDetector` for
  sliding-bit-correlator frame alignment.
- `Mdc1200Decoder` for the Motorola MDC-1200 signaling protocol —
  see scope caveat below.
- `FiregroundDecoder` API stub for a future v0.2+ implementation.
- `Mdc1200Synthesizer` (in `package:radio_signaling/tools.dart`) for
  generating test-grade burst audio.

### Known limitations

**v0.1 has not yet been tested against real off-air MDC-1200 audio.**
The package implements the full on-the-air codeword layout (112-bit
interleaved blocks, 16×7 block de-interleaver, LSB-first byte packing,
CRC verification) and matches a known-good production decoder
implementation in protocol semantics. It *should* decode real audio,
but until we have captured Motorola bursts to run through it, the
real-world success rate is unknown.

What v0.1 does *not* implement:

- **Convolutional error correction.** The 64 bits of redundancy in
  each codeword are discarded; CRC is the only integrity check. A
  real Motorola receiver uses those bits to correct single-bit errors
  via a (112, 48) inner code. Without that, marginal-SNR captures
  that a real radio would decode may fail CRC here.
- **FM channel modeling.** No pre/de-emphasis simulation in the
  synthesizer.
- **Squelch / DOS handling.** The decoder runs continuously; bursts
  arriving in noise will be attempted regardless.

The CRC parameters (CRC-16: polynomial 0x1021, init 0x0000, reflect-in,
reflect-out, xor-out 0xFFFF) are verified against the BatLabs
known-good test vector (PTT-ID unit 1234 produces transmitted CRC bytes
2E 3E, which the algorithm output represents as 0x3E2E little-endian).
The parameters were additionally cross-checked against a working
production MDC-1200 decoder.

### Demodulator choices

The MDC-1200 decoder offers two demodulators via the `demodulator`
constructor parameter:

- `Mdc1200Demodulator.goertzel` (default, **validated**): two Goertzel
  filters at 1200/1800 Hz with Mueller-Müller-style symbol-clock
  recovery. Used by all passing integration tests.
- `Mdc1200Demodulator.multiPhase` (**pending real-audio validation**):
  five parallel non-coherent demodulators at staggered phase offsets,
  each with its own framing pipeline. A verbatim port of a working
  production C# decoder that targets 8000 Hz real off-air audio. On
  the package's clean synthesizer output it currently produces an
  incorrect bit pattern, so its integration test is `skip`-marked.
  The API is exposed for experimentation; treat as experimental.

Use `goertzel` unless you have a specific reason to try `multiPhase`
with real audio.
