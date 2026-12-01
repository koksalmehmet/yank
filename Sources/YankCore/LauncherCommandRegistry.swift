// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherCommandRegistry: Sendable {
    struct Entry: Sendable {
        let command: LauncherCommand
        let title: LauncherSearchText
        let keywords: [LauncherSearchText]

        init(_ command: LauncherCommand) {
            self.command = command
            title = LauncherSearchText(command.title)
            keywords = command.keywords.map(LauncherSearchText.init)
        }
    }

    private var entriesByID: [LauncherCommand.ID: Entry] = [:]

    var entries: [Entry] { Array(entriesByID.values) }

    public init() {}

    public mutating func replaceCommands(of provider: String, with commands: [LauncherCommand]) {
        entriesByID = entriesByID.filter { $0.key.provider != provider }
        for command in commands {
            entriesByID[command.id] = Entry(command)
        }
    }
}
