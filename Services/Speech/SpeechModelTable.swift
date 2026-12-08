// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One speech model Yank can download. The size and SHA-256 are what the publisher lists for the file; the
/// download is refused when either differs.
struct SpeechModel: Identifiable, Equatable, Sendable {
    /// The id that syncs as `speechModel`: 1 to 64 characters from `a-z`, `0-9`, `.`, `_` and `-`.
    let id: String
    let title: String
    let detail: String
    let url: URL
    let bytes: Int64
    let sha256: String

    var fileName: String { url.lastPathComponent }

    var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// The models this Mac offers, all run by the one engine pinned in `docs/transcribe-cpp/README.md`.
enum SpeechModelTable {
    static let all: [SpeechModel] = [
        SpeechModel(
            id: "parakeet-tdt-0.6b-v3-q8_0", title: "Parakeet v3", detail: "25 European languages, most accurate",
            url: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf/resolve/main/parakeet-tdt-0.6b-v3-Q8_0.gguf")!,
            bytes: 739_508_576, sha256: "5859f77944efcd8eafa23a6350731960b2b55b2203df51f319665c807d802cc7"
        ),
        SpeechModel(
            id: "parakeet-tdt-0.6b-v2-q8_0", title: "Parakeet v2", detail: "English only, accurate",
            url: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v2-gguf/resolve/main/parakeet-tdt-0.6b-v2-Q8_0.gguf")!,
            bytes: 729_574_912, sha256: "f0d0e99cebb6d3b83f1f7069b82b5d3c2e39a54545b0da039cb4bafd9c4e5caa"
        ),
        SpeechModel(
            id: "parakeet-tdt_ctc-110m-q8_0", title: "Parakeet small", detail: "English only, fastest",
            url: URL(string: "https://huggingface.co/handy-computer/parakeet-tdt_ctc-110m-gguf/resolve/main/parakeet-tdt_ctc-110m-Q8_0.gguf")!,
            bytes: 135_373_280, sha256: "7dd44c74a331d788a4e5f8b16913b3feb29ced22cf5613aad0e0f6cd30516296"
        )
    ]

    static func model(id: String?) -> SpeechModel {
        all.first { $0.id == id } ?? all[0]
    }
}
