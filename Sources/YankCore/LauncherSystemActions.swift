// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

@MainActor
protocol LauncherSystemCommandExecutor {
    func execute(_ command: LauncherSystemCommand) async -> Bool
}

enum LauncherSystemCommand: String, CaseIterable {
    case sleep, mute, unmute, sleepDisplays, restart, shutDown, logOut, emptyTrash
    case ejectAll, volumeUp, volumeDown

    static let provider = "system"

    var confirmationPrompt: String? {
        switch self {
        case .restart: "Press Return again to restart"
        case .shutDown: "Press Return again to shut down"
        case .logOut: "Press Return again to log out"
        case .emptyTrash: "Press Return again to empty the Trash"
        default: nil
        }
    }

    func command() -> LauncherCommand {
        let title: String
        let keywords: [String]
        switch self {
        case .sleep: (title, keywords) = ("Sleep", ["power"])
        case .mute: (title, keywords) = ("Mute", ["audio", "sound", "volume off"])
        case .unmute: (title, keywords) = ("Unmute", ["audio", "sound", "volume on"])
        case .sleepDisplays: (title, keywords) = ("Sleep Displays", ["display off", "screen off"])
        case .restart: (title, keywords) = ("Restart", ["reboot", "power"])
        case .shutDown: (title, keywords) = ("Shut Down", ["shutdown", "power off"])
        case .logOut: (title, keywords) = ("Log Out", ["sign out"])
        case .emptyTrash: (title, keywords) = ("Empty Trash", ["empty the trash"])
        case .ejectAll: (title, keywords) = ("Eject All Disks", ["eject all ejectable disks", "unmount"])
        case .volumeUp: (title, keywords) = ("Volume Up", ["raise volume", "louder"])
        case .volumeDown: (title, keywords) = ("Volume Down", ["lower volume", "quieter"])
        }
        return LauncherCommand(
            id: .init(provider: Self.provider, name: rawValue), title: title, subtitle: nil,
            keywords: keywords, defaultAction: .run, otherActions: []
        )
    }

    static func confirmation(for id: LauncherCommand.ID, action: LauncherCommand.Action) -> LauncherConfirmation.Target? {
        guard id.provider == provider, action == .run,
              let prompt = Self(rawValue: id.name)?.confirmationPrompt else { return nil }
        return .init(commandID: id, action: action, prompt: prompt)
    }

    @MainActor
    static func run(_ id: LauncherCommand.ID, action: LauncherCommand.Action,
                    confirmed: LauncherConfirmation.Target? = nil,
                    using executor: any LauncherSystemCommandExecutor) async -> Bool {
        guard id.provider == provider, action == .run, let command = Self(rawValue: id.name) else { return false }
        guard confirmed == confirmation(for: id, action: action) else { return false }
        return await executor.execute(command)
    }
}
