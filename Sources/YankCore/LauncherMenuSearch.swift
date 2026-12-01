// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherMenuSearch {
    static let maximumItems = 400
    static let pathSeparator = " › "

    struct Item: Equatable, Sendable {
        var name: String
        var title: String
        var path: String
        var shortcut: String?
        var enabled: Bool
    }

    static func path(_ titles: [String]) -> String {
        titles.joined(separator: pathSeparator)
    }

    enum Match: Equatable, Sendable {
        case one(Item)
        case none
        case ambiguous
    }

    static func match(in items: [Item], named query: String) -> Match {
        let folded = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty else { return .none }
        let paths = items.filter { same(displayPath($0), folded) }
        if paths.count == 1, let item = paths.first { return .one(item) }
        if paths.count > 1 { return .ambiguous }
        let titles = items.filter { same($0.title, folded) }
        if titles.count == 1, let item = titles.first { return .one(item) }
        if titles.count > 1 { return .ambiguous }
        return .none
    }

    private static func displayPath(_ item: Item) -> String {
        item.path.isEmpty ? item.title : item.path + pathSeparator + item.title
    }

    private static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    static func name(path: [String], title: String, occurrence: Int) -> String {
        let components = [String(occurrence)] + path + [title]
        let identity = components.map { "\($0.utf8.count):\($0)" }.joined()
        return "item/\(identity)"
    }

    static func matches(
        in items: [Item], words: String, usage: LauncherUsage = LauncherUsage(), now: Date = .now
    ) -> [Item] {
        let visible = items.filter { item in
            item.enabled && !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let capped = Array(visible.prefix(maximumItems))
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return capped }
        return rank(capped, words: words, usage: usage, now: now)
    }

    private static func rank(_ items: [Item], words: String, usage: LauncherUsage, now: Date) -> [Item] {
        var byName: [String: Item] = [:]
        var commands: [LauncherCommand] = []
        commands.reserveCapacity(items.count)
        for item in items where byName[item.name] == nil {
            byName[item.name] = item
            commands.append(LauncherCommand(
                id: .init(provider: LauncherPrefix.menu.rawValue, name: item.name),
                title: item.title, subtitle: nil, keywords: [],
                defaultAction: .run, otherActions: [], hasStableIdentity: false
            ))
        }
        var registry = LauncherCommandRegistry()
        registry.replaceCommands(of: LauncherPrefix.menu.rawValue, with: commands)
        return LauncherSearch.commands(
            matching: words, in: registry, usage: usage, now: now, limit: commands.count
        ).compactMap { byName[$0.id.name] }
    }
}

struct LauncherMenuShortcut: Equatable, Sendable {
    var character: String?
    var glyph: Int?
    var virtualKey: Int?
    var modifiers: UInt32

    static let shift = UInt32(1 << 0)
    static let option = UInt32(1 << 1)
    static let control = UInt32(1 << 2)
    static let noCommand = UInt32(1 << 3)

    var label: String? {
        guard let key = key else { return nil }
        var text = ""
        if modifiers & Self.control != 0 { text += "⌃" }
        if modifiers & Self.option != 0 { text += "⌥" }
        if modifiers & Self.shift != 0 { text += "⇧" }
        // Command is included unless this bit is set.
        if modifiers & Self.noCommand == 0 { text += "⌘" }
        text += key
        return text
    }

    private var key: String? {
        if let character, character == " " { return "␣" }
        if let character = character?.trimmingCharacters(in: .whitespacesAndNewlines), !character.isEmpty {
            if character.count == 1, let letter = character.first, letter.isLetter {
                return String(letter).uppercased()
            }
            return character
        }
        if let glyph, glyph != 0, let label = Self.glyphs[glyph] { return label }
        if let virtualKey, virtualKey != 0, let label = Self.virtualKeys[virtualKey] { return label }
        return nil
    }

    private static let glyphs: [Int: String] = [
        0x02: "⇥", 0x03: "⇤", 0x04: "⌅", 0x09: "␣", 0x0A: "⌦", 0x0B: "↩", 0x0C: "↩", 0x0D: "↩",
        0x17: "⌫", 0x1B: "⎋", 0x61: "␣", 0x62: "⇞", 0x64: "←", 0x65: "→", 0x67: "?", 0x68: "↑",
        0x6A: "↓", 0x6B: "⇟", 0x6F: "F1", 0x70: "F2", 0x71: "F3", 0x72: "F4", 0x73: "F5",
        0x74: "F6", 0x75: "F7", 0x76: "F8", 0x77: "F9", 0x78: "F10", 0x79: "F11", 0x7A: "F12"
    ]

    private static let virtualKeys: [Int: String] = [
        0x24: "↩", 0x30: "⇥", 0x31: "␣", 0x33: "⌫", 0x35: "⎋", 0x73: "↖", 0x74: "⇞", 0x75: "⌦",
        0x77: "↘", 0x79: "⇟", 0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
        0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12", 0x69: "F13",
        0x6B: "F14", 0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑"
    ]
}
