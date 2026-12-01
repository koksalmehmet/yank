// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherScope: String, CaseIterable, Sendable {
    case all
    case clips
    case snippets
    case quicklinks

    func commands(
        matching query: String,
        in registry: LauncherCommandRegistry,
        usage: LauncherUsage,
        now: Date,
        limit: Int,
        aliases: LauncherAliases = LauncherAliases()
    ) -> [LauncherCommand] {
        LauncherSearch.commands(
            matching: query, in: registry, includingProvider: includes,
            usage: usage, now: now, limit: limit, aliases: aliases
        )
    }

    private func includes(_ provider: String) -> Bool {
        switch self {
        case .all: provider != Self.clips.rawValue
        case .clips: false
        case .snippets: provider == LauncherLibrary.snippetProvider || provider == LauncherLibrary.sharedSnippetProvider
        case .quicklinks: provider == LauncherLibrary.quicklinkProvider
        }
    }
}
