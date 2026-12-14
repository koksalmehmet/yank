// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Observation

enum YankSettingsPlace: String, CaseIterable, Identifiable {
    case general, history, devices, commands

    var id: Self { self }
    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .history: "clock.arrow.circlepath"
        case .devices: "laptopcomputer.and.iphone"
        case .commands: "bolt"
        }
    }
}

@MainActor
@Observable
final class YankSettingsNavigation {
    var place: YankSettingsPlace = .general
    private(set) var selectedRow: String?
    private(set) var request = 0
    var expanded: Set<YankSettingsDetail> = []

    func show(_ place: YankSettingsPlace, setting: String? = nil) {
        if self.place != place || setting == nil { expanded.removeAll() }
        if let setting, let group = YankSettingsDetail.group(for: setting) { expanded.insert(group) }
        self.place = place
        selectedRow = setting
        request += 1
    }
}

/// Optional groups open when a search result points inside them.
enum YankSettingsDetail: String, CaseIterable {
    case voice = "Voice and dictation"
    case permissions = "Mac permissions"
    case clipboard = "Clipboard options"
    case sources = "Search sources"
    case utilities = "Built-in commands"
    case intelligence = "AI and writing"
    case agents = "Connected agents"

    var place: YankSettingsPlace {
        switch self {
        case .voice, .permissions: .general
        case .clipboard: .history
        case .sources, .utilities, .intelligence, .agents: .commands
        }
    }

    static func group(for tool: YankTool.ID) -> Self? {
        switch tool {
        case .launcher, .clipboard: nil
        case .applications, .files, .snippets, .quicklinks, .shortcuts, .scripts, .bookmarks,
             .tabs, .calendar, .reminders: .sources
        case .writing, .ai: .intelligence
        case .calc, .timers, .windows, .menus, .define, .dev, .system, .screenText, .colourPicker,
             .translate, .keepAwake: .utilities
        }
    }

    static func group(for row: String) -> Self? {
        if let group = Self(rawValue: row) { return group }
        if row.hasPrefix("permission.") { return .permissions }
        if row.hasPrefix("tool."), let tool = YankTool.ID(rawValue: String(row.dropFirst("tool.".count))) {
            return group(for: tool)
        }
        guard let setting = LauncherSetting(rawValue: row) else { return nil }
        switch setting {
        case .dictateOnHold, .speechProvider, .speechModel, .speechLanguage, .speechSpeakers,
             .speechVocabulary, .speechSwaps, .appStyles, .phonesType: return .voice
        case .ai, .aiHideSecrets, .aiAddress, .aiModel, .aiSpeechModel, .aiKey, .aiRemoveKeys,
             .aiServiceKind, .aiAgent, .aiFindAgents, .askHistory: return .intelligence
        case .awakeLidClosed, .awakeTellPhone, .translateTo: return .utilities
        case .short, .autoClear, .cleanLinks, .rememberClipSources: return .clipboard
        case .mcpAgents: return .agents
        default: return nil
        }
    }
}
