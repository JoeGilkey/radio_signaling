// Copyright (c) 2026 radio_signaling contributors.
// SPDX-License-Identifier: MIT

/// Test-signal synthesis utilities for `package:radio_signaling`.
///
/// Imported separately from the main library so production code that
/// only needs decoders doesn't pull in synthesis routines:
///
/// ```dart
/// import 'package:radio_signaling/tools.dart';
///
/// final pcm = Mdc1200Synthesizer.ptt(unitId: 0xB147);
/// ```
///
/// The synthesizer is intended for testing and demos. It generates
/// full 112-bit interleaved MDC-1200 codewords matching the on-the-air
/// protocol layout. The 64 bits of inner-code redundancy per codeword
/// are synthesized as zeros — see [`Mdc1200Decoder`] for details on
/// what's not yet implemented (real inner-code error correction).
library;

export 'src/tools/c4fm_synthesizer.dart';
export 'src/tools/mdc1200_synthesizer.dart';
