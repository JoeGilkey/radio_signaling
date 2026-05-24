# radio_signaling examples

Two CLIs:

- `synthesize_wav.dart` — generate a test WAV file with synthetic
  MDC-1200 bursts.
- `decode_wav.dart` — read a WAV file and print decoded events.

Round-trip:

```sh
dart run example/synthesize_wav.dart /tmp/test.wav
dart run example/decode_wav.dart /tmp/test.wav
```

Expected output, roughly:

```
Wrote /tmp/test.wav: ~177000 samples at 22050 Hz (~8s)
Loaded ~177000 samples at 22050 Hz (~8s)
[0.x s] Mdc1200Event(pttId, unit=B147, op=0x01, arg=0x80, q=0.99, integrity=true)
[x.x s] Mdc1200Event(emergency, unit=9999, op=0x00, arg=0x80, q=0.99, integrity=true)
[x.x s] Mdc1200Event(pttId, unit=1234, op=0x01, arg=0x80, q=0.99, integrity=true)
Done. 3 decode(s).
```

The synthesizer produces full 112-bit interleaved codewords matching
the on-the-air protocol layout. A successful round trip here proves
the DSP, the 16×7 de-interleaver, and the framing pipeline are
correct end-to-end. It does **not** prove that the decoder will work
on real radio audio — that requires validation against captured
Motorola bursts (pending). See the package
[CHANGELOG](../CHANGELOG.md) and [README](../README.md) for details
on what's not yet implemented (inner-code error correction).
