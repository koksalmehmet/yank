// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct YankSettingsLauncher: View {
    let model: YankWindowModel
    @State private var assignment: AssignmentKind?
    @State private var folderError = false
    private let scripts = LauncherScripts()

    private var settings: SettingsManager { model.settings }

    var body: some View {
        Group {
            YankSettingsGroup("Result shortcuts") {
                YankSettingsRow(.aliases) {
                    Button("Edit…") { assignment = .alias }
                        .accessibilityLabel("Edit result aliases")
                }
                YankSettingsRow(.rowKeys) {
                    Button("Edit…") { assignment = .shortcut }
                        .accessibilityLabel("Edit result shortcuts")
                }
            }
            YankSettingsGroup("Search and commands", setting: .integrations) {
                YankSettingsRow(.appSort) {
                    Picker(LauncherSetting.appSort.name, selection: Binding(
                        get: { settings.launcherAppSortOrder },
                        set: { settings.setLauncherAppSortOrder($0) }
                    )) {
                        ForEach(LauncherAppSortOrder.allCases, id: \.self) { order in
                            Text(order.title).tag(order)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                let tools = YankCommandCatalog.commandTools
                ForEach(tools) { tool in
                    toolToggle(tool)
                    if tool.id == .translate, #available(macOS 15.0, *) {
                        LauncherTranslationLanguageRow(settings: settings)
                        LauncherLearningLanguagesRow(settings: settings)
                    }
                }
            }
            YankSettingsGroup("Integrations") {
                ForEach(LauncherIntegration.allCases, id: \.self) { integration in
                    toolToggle(YankTool.tool(integration.toolID))
                }
                YankSettingsRow(.openFolder) {
                    Button("Open in Finder") {
                        Task { folderError = !(await scripts.openFolder()) }
                    }
                }
                if folderError {
                    Text("Could not open the scripts folder.")
                        .foregroundStyle(Color.yankDanger)
                        .font(.system(size: TypeScale.control))
                        .padding(.horizontal, Space.lg)
                        .padding(.bottom, Space.md)
                }
            }
            SettingsAISection(settings: settings.launcherAI, setting: model.settingsNavigation.selectedRow)
            SettingsAgentsSection(settings: settings, mcpServer: model.status.mcpServer)
            YankSettingsGroup("Permissions", setting: .permissions) {
                let permissions = YankPermission.allCases.filter { $0 != .accessibility }
                ForEach(permissions) { permission in
                    YankSettingsRow("permission.\(permission.rawValue)", title: permission.settingsName) {
                        YankSettingsPermission(permission: permission, permissions: model.permissions)
                    }
                }
            }
        }
        .sheet(item: $assignment) { kind in
            YankSettingsAssignments(kind: kind, launcher: model.launcher)
        }
    }

    private func toolToggle(_ tool: YankTool) -> some View {
        YankSettingsToggle("tool.\(tool.id.rawValue)", title: tool.name, isOn: Binding(
            get: { settings.isToolEnabled(tool.id) },
            set: { settings.setToolEnabled(tool.id, enabled: $0) }
        ))
    }
}

private enum AssignmentKind: String, Identifiable {
    case alias, shortcut

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alias: "Result aliases"
        case .shortcut: "Result shortcuts"
        }
    }

    var emptyMessage: String {
        switch self {
        case .alias: "Assign an alias from a result’s Actions menu."
        case .shortcut: "Assign a shortcut from a result’s Actions menu."
        }
    }
}

private struct YankSettingsAssignments: View {
    let kind: AssignmentKind
    let launcher: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var aliasFocused: Bool
    @State private var query = ""
    @State private var aliasItem: LauncherItem?
    @State private var alias = ""
    @State private var aliasError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text(kind.title)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            TextField("Search results", text: $query)
                .textFieldStyle(.roundedBorder)
                .disabled(launcher.recordingKeyFor != nil)
            if let item = aliasItem { aliasEditor(item) }
            if let item = launcher.recordingKeyFor { recorder(item) }

            let items = filteredItems
            if items.isEmpty {
                Text(query.isEmpty ? kind.emptyMessage : "No matching results.")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            resultRow(item)
                            if item.id != items.last?.id { YankSettingsRule() }
                        }
                    }
                    .background(Color.yankRaised)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.md))
                }
                .disabled(aliasItem != nil || launcher.recordingKeyFor != nil)
            }
            Button("Done") { dismiss() }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .disabled(aliasItem != nil || launcher.recordingKeyFor != nil)
        }
        .padding(Space.xxxl)
        .frame(width: 490, height: 370)
        .onDisappear { launcher.cancelRecordingKey() }
    }

    private var filteredItems: [LauncherItem] {
        let items = kind == .alias ? launcher.settingsAliasItems : launcher.settingsKeyItems
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? items : items.filter { item in
            item.command.title.localizedStandardContains(term) ||
                launcher.settingsAlias(for: item)?.localizedStandardContains(term) == true
        }
    }

    private func resultRow(_ item: LauncherItem) -> some View {
        YankSettingsRow(item.id.storageKey, title: item.command.title) {
            switch kind {
            case .alias:
                if let existing = launcher.settingsAlias(for: item) {
                    Text(existing).foregroundStyle(.secondary).lineLimit(1)
                }
                Button("Edit…") {
                    aliasItem = item
                    alias = launcher.settingsAlias(for: item) ?? ""
                    aliasError = nil
                    aliasFocused = true
                }
                .accessibilityLabel("Edit alias for \(item.command.title)")
            case .shortcut:
                if let shortcut = launcher.settingShortcut(for: item) {
                    LauncherKeycaps(keys: shortcut.keycaps)
                        .accessibilityLabel(shortcut.displayString)
                }
                Button("Record…") { launcher.beginRecordingKey(for: item) }
                    .accessibilityLabel("Record shortcut for \(item.command.title)")
            }
        }
    }

    private func aliasEditor(_ item: LauncherItem) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(item.command.title).fontWeight(.semibold)
            HStack(spacing: Space.md) {
                TextField("Alias", text: $alias)
                    .textFieldStyle(.roundedBorder)
                    .focused($aliasFocused)
                    .onSubmit { saveAlias(alias, for: item) }
                if launcher.settingsAlias(for: item) != nil {
                    Button("Remove") { saveAlias("", for: item) }
                }
                Button("Cancel") { aliasItem = nil }
                Button("Save") { saveAlias(alias, for: item) }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(AppTheme.active.onAccent)
                    .tint(AppTheme.active.color)
            }
            if let aliasError {
                Text(aliasError).foregroundStyle(Color.yankDanger)
            }
        }
        .font(.system(size: TypeScale.body))
    }

    private func saveAlias(_ value: String, for item: LauncherItem) {
        aliasError = launcher.setSettingsAlias(value, for: item)
        if aliasError == nil { aliasItem = nil }
    }

    private func recorder(_ item: LauncherItem) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: Space.md) {
                Text(item.command.title).fontWeight(.semibold)
                Spacer()
                if launcher.settingShortcut(for: item) != nil {
                    Button("Remove Shortcut") { launcher.removeRecordedKey() }
                }
                Button("Cancel") { launcher.cancelRecordingKey() }
            }
            Text(launcher.shortcutError ?? "Press a shortcut")
                .foregroundStyle(launcher.shortcutError == nil ? .secondary : Color.yankDanger)
        }
        .font(.system(size: TypeScale.body))
        .background {
            KeyRecorder(isRecording: true, onRecord: { code, modifiers in
                launcher.recordKey(.init(keyCode: code, modifiers: modifiers))
            }, onConflict: { conflict in
                if let conflict { launcher.shortcutError = "\(conflict) is reserved by macOS." }
            }, onCancel: launcher.cancelRecordingKey)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }
}
