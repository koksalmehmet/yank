// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

struct YankTool: Identifiable, Sendable {
    enum ID: String, Hashable, Sendable {
        case clipboard, launcher, applications, files, snippets, quicklinks, calc, emoji, timers, note
        case windows, menus, define, dev, system, shortcuts, scripts, bookmarks, tabs, calendar, reminders, ai
        case screenText, colourPicker, translate, keepAwake, shelf, writing

        var isAvailable: Bool {
            if self == .translate {
                if #available(macOS 15.0, *) { return true }
                return false
            }
            return true
        }
    }

    enum Storage: Sendable {
        case capturePause, launcherIntegrations, tools
    }

    let id: ID
    let name: String
    let permissions: [YankPermission]
    let storage: Storage
    let defaultEnabled = true
    private let providers: [String]

    private init(_ id: ID, _ name: String, permissions: [YankPermission] = [],
                 storage: Storage = .tools, providers: [String]? = nil) {
        self.id = id
        self.name = name
        self.permissions = permissions
        self.storage = storage
        self.providers = providers ?? [id.rawValue]
    }

    static let all: [Self] = [
        .init(.clipboard, "Clipboard history", permissions: [.accessibility], storage: .capturePause, providers: []),
        .init(.launcher, "Launcher", providers: []),
        .init(.applications, "Applications"),
        .init(.files, "Files"),
        .init(.shelf, "Shelf"),
        .init(.snippets, "Snippets"),
        .init(.quicklinks, "Quicklinks"),
        .init(.calc, "Calculator", providers: ["calculator"]),
        .init(.emoji, "Emoji"),
        .init(.timers, "Timers", permissions: [.notifications], providers: ["timer"]),
        .init(.screenText, "Grab Text"),
        .init(.colourPicker, "Pick Colour"),
        .init(.translate, "Translate", permissions: [.accessibility]),
        .init(.writing, "Writing helpers", permissions: [.accessibility]),
        .init(.keepAwake, "Keep Awake"),
        .init(.note, "Floating note"),
        .init(.windows, "Window commands", permissions: [.accessibility], providers: ["windows", "switchWindows"]),
        .init(.menus, "Menu search", permissions: [.accessibility], providers: ["menu"]),
        .init(.define, "Dictionary"),
        .init(.dev, "Developer tools", providers: ["developer"]),
        .init(.system, "System commands", permissions: [.automation], providers: ["system", LauncherQuitApplications.provider]),
        .init(.shortcuts, "Apple Shortcuts", permissions: [.automation], storage: .launcherIntegrations),
        .init(.scripts, "Scripts", storage: .launcherIntegrations),
        .init(.bookmarks, "Browser bookmarks", permissions: [.fullDiskAccess], storage: .launcherIntegrations),
        .init(.tabs, "Browser tabs", permissions: [.automation], storage: .launcherIntegrations),
        .init(.calendar, "Calendar", permissions: [.calendar], storage: .launcherIntegrations),
        .init(.reminders, "Reminders", permissions: [.reminders], storage: .launcherIntegrations),
        .init(.ai, "AI commands"),
    ]

    private static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    private static let byProvider = Dictionary(uniqueKeysWithValues: all.flatMap { tool in
        tool.providers.map { ($0, tool.id) }
    })

    static func tool(_ id: ID) -> Self {
        guard let tool = byID[id] else { preconditionFailure("Missing Yank tool: \(id.rawValue)") }
        return tool
    }

    static func id(forProvider provider: String) -> ID? { byProvider[provider] }

    @MainActor
    func activePermissions(in settings: SettingsManager) -> [YankPermission] {
        guard id == .clipboard || settings.isToolEnabled(id) else { return [] }
        return id == .launcher && settings.caretLauncherEnabled ? [.accessibility] : permissions
    }
}
