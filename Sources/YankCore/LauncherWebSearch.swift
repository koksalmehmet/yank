// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherWebSearch {
    struct Result {
        let command: LauncherCommand
        let url: URL
    }

    static func fallback(
        for query: String, hasMatches: Bool, library: LauncherLibrary, usage: LauncherUsage, now: Date
    ) -> [Result] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hasMatches, !term.isEmpty else { return [] }
        return zip(library.quicklinkCommands, library.quicklinks)
            .compactMap { command, link -> Result? in
                guard link.takesQuery, let url = link.url(query: term) else { return nil }
                return Result(
                    command: LauncherCommand(
                        id: command.id, title: "Search \(link.name) for “\(term)”", subtitle: nil,
                        keywords: [], defaultAction: .open, otherActions: []
                    ),
                    url: url
                )
            }
            .sorted { left, right in
                let leftWeight = usage.weight(of: left.command.id, at: now)
                let rightWeight = usage.weight(of: right.command.id, at: now)
                if leftWeight != rightWeight { return leftWeight > rightWeight }
                if left.command.title != right.command.title { return left.command.title < right.command.title }
                return left.command.id.storageKey < right.command.id.storageKey
            }
    }
}
