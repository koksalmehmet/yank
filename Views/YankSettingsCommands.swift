// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankSettingsCommands: View {
    let model: YankWindowModel

    private var navigation: YankSettingsNavigation { model.settingsNavigation }
    private var settings: SettingsManager { model.settings }

    var body: some View {
        let library = model.launcher.toolLibrary
        if !library.tools.isEmpty {
            YankSettingsRow("custom", title: "Custom commands") {
                Text(library.tools.count.formatted()).foregroundStyle(.secondary)
                Button("Manage…") { navigation.show(.commands, setting: "tools") }
                    .accessibilityLabel("Manage custom commands")
            }
        }
        if let notice = library.notice {
            HStack {
                Text(notice)
                    .foregroundStyle(Color.yankDanger)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Dismiss", action: library.clearNotice)
            }
            .padding(.vertical, Space.md)
        }
        toolGroup(.sources)
        toolGroup(.utilities)
        YankSettingsDisclosure(.intelligence, navigation: navigation, summary: settings.launcherAI.provider.title) {
            SettingsAISection(settings: settings.launcherAI, setting: navigation.selectedRow)
            toolToggle(YankTool.tool(.writing))
            YankSettingsToggle(.askHistory, isOn: Binding(
                get: { settings.askYourHistory }, set: { settings.setAskYourHistory($0) }
            ))
            toolToggle(YankTool.tool(.ai))
        }
        YankSettingsDisclosure(.agents, navigation: navigation, summary: settings.mcpServerEnabled ? "On" : "Off") {
            SettingsAgentsSection(settings: settings, mcpServer: model.status.mcpServer)
        }
        SettingsDigestSection(settings: settings)
    }

    private func toolGroup(_ detail: YankSettingsDetail) -> some View {
        let tools = YankTool.all.filter { $0.id.isAvailable && YankSettingsDetail.group(for: $0.id) == detail }
        let enabled = tools.filter { settings.isToolEnabled($0.id) }.count
        return YankSettingsDisclosure(detail, navigation: navigation, summary: "\(enabled) of \(tools.count) on") {
            ForEach(tools) { tool in
                toolToggle(tool)
                if tool.id == .translate, #available(macOS 15.0, *) {
                    LauncherTranslationLanguageRow(settings: settings)
                }
                if tool.id == .keepAwake {
                    YankSettingsToggle(.awakeLidClosed, isOn: saved(\.awakeLidClosed, in: settings))
                    YankSettingsToggle(.awakeTellPhone, isOn: saved(\.awakeTellPhone, in: settings))
                }
            }
        }
    }

    private func toolToggle(_ tool: YankTool) -> some View {
        YankSettingsToggle("tool.\(tool.id.rawValue)", title: tool.settingsTitle, isOn: Binding(
            get: { settings.isToolEnabled(tool.id) },
            set: { settings.setToolEnabled(tool.id, enabled: $0) }
        ))
    }
}

extension YankTool {
    var settingsTitle: String {
        switch id {
        case .writing: "Fix writing and change tone"
        case .ai: "AI commands and plans"
        case .files: "Search files"
        case .translate: "Translate text"
        default: name
        }
    }
}
