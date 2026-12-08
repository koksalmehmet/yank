// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankSettingsCommands: View {
    let model: YankWindowModel

    private static let toolsTogether: [YankTool.ID] = [.screenText, .colourPicker, .keepAwake]

    private var settings: SettingsManager { model.settings }

    var body: some View {
        YankSettingsGroup {
            SettingsAISection(settings: settings.launcherAI, setting: model.settingsNavigation.selectedRow)
            YankSettingsToggle("tool.writing", title: "Fix writing and Change tone", isOn: toolBinding([.writing]))
            if #available(macOS 15.0, *) {
                LauncherTranslationLanguageRow(settings: settings)
            }
            YankSettingsToggle(.askHistory, isOn: Binding(
                get: { settings.askYourHistory }, set: { settings.setAskYourHistory($0) }
            ))
            YankSettingsToggle("tool.ai", title: "Do: plans that act on files and apps", isOn: toolBinding([.ai]))
            YankSettingsToggle("tool.commands", title: "Grab text, Pick colour, Keep awake",
                               isOn: toolBinding(Self.toolsTogether))
            YankSettingsToggle(.awakeLidClosed, isOn: saved(\.awakeLidClosed, in: settings))
            YankSettingsToggle(.awakeTellPhone, isOn: saved(\.awakeTellPhone, in: settings))
            YankSettingsToggle("tool.files", title: "Search files", isOn: toolBinding([.files]))
            SettingsDigestSection(settings: settings)
            SettingsSpeechSection(settings: settings, models: model.status.speechModels)
            SettingsAgentsSection(settings: settings, mcpServer: model.status.mcpServer)
        }
    }

    private func toolBinding(_ tools: [YankTool.ID]) -> Binding<Bool> {
        Binding(
            get: { tools.allSatisfy { settings.isToolEnabled($0) } },
            set: { enabled in tools.forEach { settings.setToolEnabled($0, enabled: enabled) } }
        )
    }
}
