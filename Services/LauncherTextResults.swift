// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherTextResults {
    static let menuSymbol = "filemenu.and.cursorarrow"
    static let defineSymbol = "book.closed"

    static func webSearchURL(for term: String) -> URL? {
        guard !term.isEmpty else { return nil }
        var address = URLComponents()
        address.scheme = "https"
        address.host = "www.google.com"
        address.path = "/search"
        address.queryItems = [URLQueryItem(name: "q", value: term)]
        return address.url
    }

    static func prompt(_ prefix: LauncherPrefix) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: prefix.commandID, title: prefix.rawValue, subtitle: nil, keywords: [],
                defaultAction: .enterInput, otherActions: []
            ),
            icon: .symbol(prefix == .menu ? menuSymbol : defineSymbol)
        )
    }

    static func menuRows(
        matching words: String, in items: [LauncherMenuSearch.Item], reader: LauncherMenuReader,
        usage: LauncherUsage, now: Date
    ) -> [LauncherItem] {
        LauncherMenuSearch.matches(in: items, words: words, usage: usage, now: now).map { item in
            LauncherItem(
                command: LauncherCommand(
                    id: .init(provider: LauncherPrefix.menu.rawValue, name: item.name),
                    title: item.title, subtitle: item.path.isEmpty ? nil : item.path, keywords: [],
                    defaultAction: .run, otherActions: [], hasStableIdentity: false
                ),
                icon: .symbol(menuSymbol),
                content: .menu(reader),
                shortcutLabel: item.shortcut
            )
        }
    }

    static func definitionRow(word: String, text: String, expanded: Bool) -> LauncherItem? {
        guard let preview = LauncherDefinition.preview(text) else { return nil }
        return LauncherItem(
            command: LauncherCommand(
                id: LauncherPrefix.define.commandID, title: word, subtitle: preview, keywords: [],
                defaultAction: .copy, otherActions: []
            ),
            icon: .symbol(defineSymbol),
            content: .definition(text, expanded: expanded)
        )
    }

    static func emojiRows(matching words: String, in catalog: [LauncherEmoji], usage: LauncherUsage) -> [LauncherItem] {
        LauncherEmoji.matching(words, in: catalog, usage: usage).map { emoji in
            LauncherItem(
                command: LauncherCommand(
                    id: emoji.id, title: emoji.name, subtitle: nil, keywords: [],
                    defaultAction: .paste, otherActions: [.copy]
                ),
                icon: .none, content: .emoji(emoji.glyph)
            )
        }
    }

    static func startTimer(_ request: LauncherTimer) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: LauncherPrefix.timer.commandID, title: request.preview, subtitle: "Ends when Yank quits", keywords: [],
                defaultAction: .startTimer, otherActions: [], hasStableIdentity: false
            ),
            icon: .symbol("timer"), content: .startTimer(request)
        )
    }

    static func runningTimer(_ timer: LauncherTimers.Running) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: .init(provider: LauncherPrefix.timer.rawValue, name: timer.id.uuidString),
                title: timer.title, subtitle: nil, keywords: [], defaultAction: .cancelTimer, otherActions: [],
                hasStableIdentity: false
            ),
            icon: .symbol("timer"), content: .runningTimer(timer)
        )
    }

    static func note(_ argument: LauncherPrefix.Argument) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: LauncherPrefix.note.commandID, title: "Note", subtitle: nil, keywords: [],
                defaultAction: .init(id: "note", title: argument == .prompt ? "Toggle Note" : "Append"),
                otherActions: []
            ),
            icon: .symbol("note.text"), content: .note(argument)
        )
    }
}
