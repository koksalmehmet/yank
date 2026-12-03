// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

enum LauncherIntegration: String, CaseIterable, Sendable {
    case shortcuts, scripts, bookmarks, tabs, calendar, reminders

    var toolID: YankTool.ID { YankTool.ID(rawValue: rawValue)! }

    var title: String { self == .scripts ? "User scripts" : YankTool.tool(toolID).name }

    var settingDetail: String {
        switch self {
        case .shortcuts: "Find and run shortcuts from the Shortcuts app."
        case .scripts: "Run scripts from Yank’s Application Scripts folder."
        case .bookmarks: "Search bookmarks saved in Safari, Firefox, Zen, and Chromium-based browsers."
        case .tabs: "Search and switch to tabs in running browsers."
        case .calendar: "Show upcoming events when you type meeting."
        case .reminders: "Create a reminder when you type remind followed by a title."
        }
    }

    var kind: String {
        switch self {
        case .shortcuts: "Shortcut"
        case .scripts: "Script"
        case .bookmarks: "Bookmark"
        case .tabs: "Tab"
        case .calendar: "Calendar"
        case .reminders: "Reminder"
        }
    }

    struct Result: Sendable {
        let command: LauncherCommand
        let symbol: String
        let run: @MainActor @Sendable () async -> Bool

        func item(for integration: LauncherIntegration) -> LauncherItem {
            LauncherItem(command: command, icon: .symbol(symbol), content: .integration(integration, run))
        }
    }

    func result(
        id: String = UUID().uuidString, title: String, subtitle: String? = nil, keywords: [String] = [],
        symbol: String, action: LauncherCommand.Action,
        run: @escaping @MainActor @Sendable () async -> Bool
    ) -> Result {
        let command = LauncherCommand(
            id: .init(provider: rawValue, name: id), title: title, subtitle: subtitle,
            keywords: [kind] + keywords, defaultAction: action, otherActions: [],
            hasStableIdentity: false
        )
        return Result(command: command, symbol: symbol, run: run)
    }
}
