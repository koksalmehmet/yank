// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherSelectionText {
    static let previewLimit = 30

    static func preview(_ text: String) -> String {
        let prefix = String(text.prefix(previewLimit))
        let line = prefix.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.dropFirst(previewLimit).isEmpty ? line : line + "…"
    }

    static func count(_ text: String) -> String {
        #if os(macOS) || os(iOS)
        var words = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, _, _, _ in words += 1
        }
        #else
        let words = text.matches(of: #/[\p{L}\p{M}\p{N}]+(?:['’][\p{L}\p{M}\p{N}]+)*/#).count
        #endif
        let characters = text.count
        return "\(words) \(words == 1 ? "word" : "words") · \(characters) \(characters == 1 ? "character" : "characters")"
    }
}
