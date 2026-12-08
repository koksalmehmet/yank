# transcribe.cpp pin

Yank's one on-device speech engine (D-2026-12-07-56). Every client links this exact source.

| | |
| --- | --- |
| Repository | https://github.com/anomalyco/transcribe.cpp (Hex's fork of https://github.com/handy-computer/transcribe.cpp) |
| Commit | `5c01a045f55ba0068b61f1a82a2628aa7bf8919f` |
| Based on upstream | `fcdf11ce393741db1bf7a84c9d3b6d74c6684866` (transcribe.cpp 0.6.0, checked 2026-12-07) |
| Licence | MIT, copy in `LICENSE` |

Why the fork: upstream has only a simple phrase boost for Parakeet. The fork's commit adds Parakeet
vocabulary rescoring with sounds-like spellings (`TRANSCRIBE_EXT_KIND_PARAKEET_VOCABULARY`), which the
dictation vocabulary needs. When upstream gains the same, moving the pin is a decision for the lead.

Copies of the public headers at that commit, unchanged, for the platform helpers:

- `include/transcribe.h`: the C API (sessions, runs, streams, capabilities).
- `include/transcribe/extensions.h`, `include/transcribe/parakeet.h`: the extension slots, including the
  vocabulary extension (`struct transcribe_parakeet_vocabulary_ext`: `boost`, `sounds_like`,
  `sounds_like_term`, `contextual_terms`).
- `include/transcribe/diarize.h`, `include/transcribe/sortformer.h`: speaker labels for meetings.
- `include/transcribe/vad.h`: voice activity detection.

Copy struct layouts and signatures from these files, never from memory.

Input is 16 kHz mono float32; each client resamples before it calls the engine.

## How Yank maps its vocabulary to the engine

A vocabulary entry (`docs/SYNC-ITEMS.md`, Settings) has a `term` and optional `soundsLike` spellings.
`vocabulary` takes the terms in priority order. `sounds_like[i]` and `sounds_like_term[i]` take the
spellings and the index of the term each belongs to. `boost` stays at -1 (the family default).
`contextual_terms` stays empty until a client has on-screen context to offer.

## Walk steps for the owner

- Build the xcframework for Apple (the package under `bindings/swift` at the pinned commit).
- Build `transcribe.dll` for Windows, the JNI library for Android (arm64-v8a) and the crate for Linux.
- Download each model once and record its revision, size and SHA-256 in the model table.

## Mac build (WI-0173)

The Mac app links the Swift package at `vendor/transcribe.cpp/bindings/swift`, a git-ignored folder.

1. Clone the pinned commit into `vendor/transcribe.cpp` (`git clone https://github.com/anomalyco/transcribe.cpp vendor/transcribe.cpp`, then check out `5c01a045f55ba0068b61f1a82a2628aa7bf8919f`).
2. Build the xcframework with `scripts/ci/build_xcframework.sh` in that folder; the package expects it at `bindings/swift/build-apple/TranscribeCpp.xcframework`.
3. Run `xcodegen`, then build.

Models are listed in `Services/Speech/SpeechModelTable.swift`. The size and SHA-256 there are what Hugging Face lists for each file (`x-linked-size`, `x-linked-etag`); check them once against the downloaded files. Models download into `~/Library/Application Support/Yank/Speech` and are left out of backups.
