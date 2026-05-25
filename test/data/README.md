# test/data

Real-world audio captures used as ground truth for decoder tests.

These are NOT synthesized — they came from the air over real radios,
were captured by a scanner or SDR, and processed (resampled, mono-mixed,
re-encoded) before landing here. They are the only test vectors in this
repo that exercise the decoders against real audio impairments (noise,
amplitude variation, FM channel filtering, etc).

## MDC-1200

All files: 22050 Hz mono 16-bit PCM WAV (decoders auto-mono-mix stereo,
but storing them mono keeps the test data small).

| File                     | Source     | Peak    | Expected decode                                       |
| ------------------------ | ---------- | ------- | ----------------------------------------------------- |
| `mdc1200_burst.wav`      | MP3 → WAV  | -21 dBFS | One PTT-ID pre-ID burst, unit `6513`                  |
| `mdc1200_preamble.wav`   | MP3 → WAV  | -19 dBFS | One PTT-ID post-ID burst, unit `6522`                 |
| `mdc1200_taiwan.wav`     | MP3 → WAV  | -17 dBFS | Multiple bursts: units `6522` (pre and post), `6239`  |
| `mdc1200_saber.wav`      | WAV → WAV  | -64 dBFS | Single decode at extremely low SNR; treated as edge case (unit `0001`, suspicious — possible CRC false-positive at this noise level) |

Expected unit IDs verified against a Python port of the C# reference
decoder (`RadioLog.AudioProcessing.Decoders.MDC1200`). The Python port
decodes each of these files; consensus across multiple of the 5
parallel demodulators is the integrity gate.

## TPS / P25 Phase 1

48000 Hz mono 16-bit PCM WAV. Decoders should auto-mono-mix; stored
mono to keep the data small.

| File                  | Source     | Duration | Expected detection                          |
| --------------------- | ---------- | -------- | ------------------------------------------- |
| `tps_motorola.wav`    | w2sjw.com  | 183 ms   | One TPS burst at ~67ms (correlation ~0.68)  |
| `tps_fdny.wav`        | w2sjw.com  | 1.67 s   | FDNY double-burst pattern: two bursts in the 1280-1340ms range, plus some earlier candidate detections among the voice traffic |

These files came from w2sjw.com's canonical radio-sounds collection.
Detection is via the cross-correlation `TpsDetector`; expected peak
positions and correlation strengths were established by running a
Python prototype of the same algorithm against these files. NID
extraction (NAC, DUID, payload) is NOT performed in v0.3; the test
file `tps_real_audio_test.dart` asserts only on detection presence,
timing, and correlation strength.

## Provenance and licensing

These files were provided by the package's primary downstream consumer
for development testing. The TPS files were sourced from w2sjw.com,
which states audio is in the public domain. The MDC files are short
clips of public-safety voice-channel signaling, sufficient for testing
decoder correctness but not large enough to function as a substitute
for actual radio traffic. If you are a copyright holder for any of these
clips and object to inclusion, please file an issue.
