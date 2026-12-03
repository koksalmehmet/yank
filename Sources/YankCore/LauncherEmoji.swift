// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherEmoji: Sendable {
    let glyph: String
    let name: String
    private let words: [Substring]

    init(glyph: String, name: String) {
        self.glyph = glyph
        self.name = name
        words = Self.words(in: name)
    }

    var id: LauncherCommand.ID { .init(provider: LauncherPrefix.emoji.rawValue, name: glyph) }

    static func matching(_ query: String, in catalog: [Self], usage: LauncherUsage) -> [Self] {
        let terms = words(in: query)
        return catalog.compactMap { emoji -> (emoji: Self, lastUsed: Date, matchesWholeWords: Bool)? in
            guard terms.allSatisfy({ term in emoji.words.contains { $0.hasPrefix(term) } }) else { return nil }
            return (emoji, usage[emoji.id]?.lastUsed ?? .distantPast,
                    terms.allSatisfy { emoji.words.contains($0) })
        }.sorted { left, right in
            if left.lastUsed != right.lastUsed { return left.lastUsed > right.lastUsed }
            if left.matchesWholeWords != right.matchesWholeWords { return left.matchesWholeWords }
            return left.emoji.glyph.unicodeScalars.lexicographicallyPrecedes(right.emoji.glyph.unicodeScalars)
        }.map(\.emoji)
    }

    private static func words(in text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
}
