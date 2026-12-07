// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherPrefix: String, CaseIterable, Sendable {
    case menu
    case define
    case timer

    var commandID: LauncherCommand.ID { .init(provider: rawValue, name: rawValue) }

    var kindLabel: String {
        switch self {
        case .menu: "Menu Item"
        case .define: "Definition"
        case .timer: "Timer"
        }
    }

    enum Argument: Equatable, Sendable {
        case prompt
        case text(String)
    }

    static func query(in text: String) -> (LauncherPrefix, Argument)? {
        let leading = text.drop(while: \.isWhitespace)
        guard !leading.isEmpty else { return nil }
        let wordEnd = leading.firstIndex(where: \.isWhitespace) ?? leading.endIndex
        let word = String(leading[..<wordEnd])
        guard let prefix = allCases.first(where: { LauncherSearch.matchesExactly($0.rawValue, query: word) }) else {
            return nil
        }
        guard wordEnd != leading.endIndex else { return (prefix, .prompt) }
        let rest = leading[leading.index(after: wordEnd)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix != .menu, rest.isEmpty { return (prefix, .prompt) }
        return (prefix, .text(rest))
    }
}
