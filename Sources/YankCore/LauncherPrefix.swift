// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherPrefix: String, CaseIterable, Sendable {
    case menu
    case define
    case emoji
    case timer
    case note

    var commandID: LauncherCommand.ID { .init(provider: rawValue, name: rawValue) }

    var kindLabel: String {
        switch self {
        case .menu: "Menu Item"
        case .define: "Definition"
        case .emoji: "Emoji"
        case .timer: "Timer"
        case .note: "Note"
        }
    }

    enum Argument: Equatable, Sendable {
        case prompt
        case text(String)
    }

    static func query(
        in text: String, aliases: LauncherAliases = LauncherAliases()
    ) -> (LauncherPrefix, Argument)? {
        let leading = text.drop(while: \.isWhitespace)
        guard !leading.isEmpty else { return nil }
        if leading.first == ":" {
            let words = leading.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return (.emoji, .text(words))
        }
        var wordEnd = leading.firstIndex(where: \.isWhitespace) ?? leading.endIndex
        let word = String(leading[..<wordEnd])
        var isNote = LauncherSearch.matchesExactly(Self.note.rawValue, query: word)
        if LauncherSearch.matchesExactly("floating", query: word) {
            let second = leading[wordEnd...].drop(while: \.isWhitespace)
            let secondEnd = second.firstIndex(where: \.isWhitespace) ?? second.endIndex
            if LauncherSearch.matchesExactly(Self.note.rawValue, query: String(second[..<secondEnd])) {
                isNote = true
                wordEnd = secondEnd
            }
        }
        let suffix = leading[wordEnd...]
        let aliasMayMatch = suffix.first == " " || suffix.allSatisfy(\.isWhitespace)
        guard let prefix = isNote ? .note : resolve(word, aliases: aliasMayMatch ? aliases : nil) else { return nil }
        guard wordEnd != leading.endIndex else { return (prefix, .prompt) }
        if prefix == .note {
            let text = suffix.drop(while: \.isWhitespace)
            return (prefix, text.isEmpty ? .prompt : .text(String(text)))
        }
        let rest = leading[leading.index(after: wordEnd)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix != .menu, rest.isEmpty { return (prefix, .prompt) }
        return (prefix, .text(rest))
    }

    private static func resolve(_ word: String, aliases: LauncherAliases?) -> LauncherPrefix? {
        if let aliases, let aliased = allCases.first(where: { prefix in
            guard let alias = aliases[prefix.commandID] else { return false }
            return LauncherSearch.matchesExactly(alias, query: word)
        }) {
            return aliased
        }
        return allCases.first { LauncherSearch.matchesExactly($0.rawValue, query: word) }
    }
}
