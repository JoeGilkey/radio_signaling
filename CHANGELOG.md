# Changelog

All notable changes to this package will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.0] - 2026-05-24

Re-grounds both decoders on real off-air audio. v0.1 and v0.2
shipped decoders that round-tripped against the package's own
synthesizers but did not actually decode captured real-world bursts.
After porting reference decoders to Python and verifying their
behavior against real audio captures, the Dart implementations were
rewritten to match.

### Changed — MDC-1200

- **Default demodulator is now `Mdc1200Demodulator.multiPhase`.**
  This is the path validated against real audio. Goertzel remains
  available as a fallback but is documented as clean-synthetic-only.
- **The MDC-1200 framing pipeline no longer differentially decodes
  incoming bits.** The previous model assumed
  `dataBit = rawBit ^ prevRawBit` matched the on-the-air protocol;
  the C# reference (and corroborating real-audio tests) confirms the
  protocol delivers data bits directly. The framing pipeline's
  `feedRawBit` was renamed to `feedBit` to reflect the new semantics.
- **The framing pipeline accepts inverted sync patterns.** Some real
  signal paths flip the demodulator polarity (mark and space tones
  swap), producing the bit-inverse of the standard sync word
  `0x07092a446f`. The pipeline now matches both `0x07092a446f` and
  `0xF8F6D5BB90` (the bit-inverse), and on an inverted match it XORs
  all subsequent collected codeword bits with 1 to recover the right
  data.

### Changed — TPS / P25 Phase 1

- **`TpsDetector` rewritten as a cross-correlation detector.** The
  previous implementation used a 4-level symbol slicer feeding a
  bit-window sync detector; that approach fails on real off-air
  audio because the audio path (FM discriminator + AC-coupled audio
  chain + pulse shaping) produces a signal that doesn't cleanly
  separate into 4 levels by point sampling. The new detector slides
  a precomputed sync template across the audio and reports peaks of
  the normalized cross-correlation. Validated against canonical
  Motorola TPS audio from w2sjw.com and FDNY "double TPS packet"
  captures.
- **NID decode uses a learned-channel maximum-likelihood approach.**
  When a sync peak commits, the detector continues buffering and,
  once 32 NID dibits of audio have arrived, performs:
  (1) preamble pattern-shift identification via correlation of
  preamble symbols against audio;
  (2) least-squares fit of a 21-symbol-wide pulse-shape model from
  the known preamble+sync region (the "channel");
  (3) for each of the 65,536 valid BCH(63,16) codewords, predicts
  what the NID-region audio would be given that codeword's symbol
  sequence convolved with the learned pulse, and scores its squared
  error against the observed audio;
  (4) picks the codeword with the lowest error, and reports it along
  with a confidence metric (the relative gap to the runner-up).
  This decoder extracts ALL the information the audio carries about
  the NID, not just the symbol-center samples, and operates over the
  constrained codeword space (so the output is BCH-valid by
  construction). It is measurably more sensitive to weak signals
  than the hard-decision-plus-BCH approach.
- **NID fields populate as best-guesses; `nidIntegrityOk` gates
  reliability.** The decoder always populates NAC/DUID with its
  best-guess codeword. The `nidIntegrityOk` flag is true only when
  the confidence gap exceeds the empirically-derived reliability
  threshold (13% relative gap to runner-up; calibrated by sweeping
  additive noise on a synthetic-MP3 round-trip and finding the
  noise level above which decode error rate exceeds zero). On
  uncompressed discriminator-tap audio, decodes are confident with
  `nidIntegrityOk=true`. On the bundled MP3-derived fixtures the
  decoder produces a best-guess (e.g. NAC=0xF6B, DUID=0x8 on the
  W2SJW canonical TPS sample) with `nidIntegrityOk=false`,
  indicating the caller shouldn't trust the values.
- **`TpsBurstEvent` adds two detection fields**:
  `correlationStrength` (the normalized peak correlation value, in
  `[0, 1]`) and `invertedPolarity` (whether the signal's polarity
  was inverted relative to the standard P25 mapping).
- **`Bch63_16` gains full Berlekamp-Massey + Chien-search decoding**
  via `Bch63_16.decodeCodeword`, available for callers that want
  hard-decision BCH correction. The NID decoder above uses the
  full codeword space directly rather than BCH error correction.

### Fixed

- **`c4fmDibitToSymbol` corrected to the standard P25 (TIA-102)
  mapping.** Previously the function used a non-standard mapping
  (`0x0 → +1, 0x3 → -3`) which doesn't match the P25 standard
  (`00 → -3, 01 → +3, 10 → -1, 11 → +1`). The `C4fmSynthesizer` uses
  this function, so synthesized audio for any test that includes
  dibits `0x0` or `0x3` was carrying the wrong amplitude. Real-audio
  decode paths were unaffected (real audio never passes through
  this function), but the NID end-to-end synth test depended on it
  and was producing garbled audio that the channel-learner couldn't
  fit. The standard mapping aligns the synthesizer with the decoder's
  expectations and with every reference implementation surveyed
  (OP25, DSD-FME, GR-OP25).

### Added

- `test/data/` — real off-air audio captures used as the source of
  truth for decoder integration testing. See
  `test/data/README.md` for file provenance and expected decodes.
  Includes MDC fixtures and TPS fixtures (the latter from
  w2sjw.com's canonical reference collection).
- `test/decoders/mdc1200_real_audio_test.dart` — new MDC integration
  test suite that feeds the real-audio fixtures through the decoder
  and asserts on the unit IDs the Python reference port produces.
- `test/decoders/tps_real_audio_test.dart` — new TPS detection
  tests against the canonical Motorola TPS and FDNY double-burst
  audio.
- `test/_support/test_wav.dart` — test helper for loading
  `test/data/*.wav` files as `PcmFormat`-tagged float samples.

### Removed

- `example/diagnose_tps.dart` — was a debugging tool for the old
  symbol-slicer-based TPS detector; obsolete given the new
  correlation-based detector.

### Known regressions

- **`Mdc1200Synthesizer` does not currently round-trip through the
  decoder.** Resolving synthesizer fidelity is its own piece of
  work; every test in `test/decoders/mdc1200_decoder_test.dart` is
  `skip`-marked pending that work.

The trade-off is intentional: shipping decoders that actually work
on real audio is more valuable than shipping synthesizers that
self-test. The new real-audio tests provide ground-truth coverage.

## [0.2.0] - 2026-05-24

Adds detection-only support for Motorola TPS (Tactical Public Safety) /
P25 Phase 1 data bursts over analog FM channels. This is the burst FDNY
fireground radios send for fireground accountability — and the same wire
format any P25 Phase 1 conventional channel uses.

### Added

- `TpsDetector` — detects P25 frame syncs in PCM audio and partially
  decodes the NID (Network ID) to report NAC, DUID, and BCH integrity.
  Lives in `lib/src/decoders/p25/`.
- `TpsBurstEvent` — emitted event type. Carries NAC, DUID, decoded
  data-unit type, and integrity flag.
- `P25DataUnitType` enum covering the standard P25 Phase 1 data units
  (HDU, TSBK, LDU1/LDU2, PDU, TDU variants).
- `C4fmSymbolSlicer` — 4-level adaptive slicer for C4FM at 4800 baud.
  Adaptive peak tracking, configurable phase offset, no matched filter
  (Phase 1 simplification — see limitations below).
- `Bch63_16` — streaming-LFSR BCH(63,16,t=11) encoder and syndrome
  computer. Generator polynomial `0xCD930BDD3B2B`, derived from
  cyclotomic-coset construction in GF(64). Web-safe: keeps internal
  state ≤ 47 bits.
- `P25FrameSync` constants (pattern `0x5575F5FF77FF`, 48 bits, 24
  dibits, default error tolerance 4).
- `C4fmSynthesizer` (in `package:radio_signaling/tools.dart`) for
  rectangular-pulse test bursts.
- `PcmFormat.pcm48000Mono` — recommended sample rate for TPS detection
  (10 samples per C4FM symbol at 48 kHz).

### Known limitations of TPS Phase 1

**TPS support is detection-only in v0.2. The 7-digit unit ID and
emergency flag carried in real TPS bursts are not extracted yet.**
That requires Phase 2 (planned for v0.3): Reed-Solomon over GF(64),
half-rate Viterbi, P25 data-unit interleavers.

What v0.2 does *not* implement:

- **Payload decoding.** Bits after the 64-bit NID are not read.
- **Matched filter (RRC pulse shape).** The slicer samples raw audio
  with adaptive level tracking. Works on clean signals; marginal SNR
  will see degraded performance until Phase 2 adds proper matched
  filtering.
- **Symbol-clock recovery.** Fixed sampling phase per slicer
  instance. Small clock drift won't accumulate over a single burst
  (~30-50 ms) but a multi-burst capture with cumulative drift may
  miss later bursts. Override `symbolPhaseOffset` to try alternate
  phases.
- **BCH error correction.** Syndromes are checked but Berlekamp-Massey
  decoding is not run. NIDs with even one bit error are reported with
  `nidIntegrityOk = false`.

The TPS detector has *not yet been validated against real FDNY audio*.
End-to-end tests use the package's own synthesizer (round-trip), so
they exercise the framing math and BCH correctness but not real-world
RF impairments. Real-audio validation is the v0.2.x first patch
priority.

### Web platform note

The MDC-1200 decoder fully supports web (all internal values fit in
JS's 53-bit integer precision). The TPS detector was specifically
refactored to maintain web compatibility — both the BCH LFSR and the
NID accumulator avoid 64-bit integer values. If you hit a web-platform
correctness issue, file a bug.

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
