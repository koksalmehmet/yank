// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsClipboard: View {
    let model: YankWindowModel

    private static let secondsPerDay: TimeInterval = 86_400
    private static let lastWeekDays: TimeInterval = 7

    @State private var pendingHistoryChange: PendingHistoryChange?
    @State private var pendingMemoryForget: PendingMemoryForget?
    @State private var showingForgetRangeSheet = false
    @State private var forgetRangeStart = Calendar.current.startOfDay(for: .now)
    @State private var forgetRangeEnd = Date.now
    @State private var editor: AppEditor?
    @State private var backupError: String?

    private var settings: SettingsManager { model.settings }
    private var store: ClipboardStore { model.store }
    private var memory: HistoryMemory { model.launcher.historyMemory }
    private var serverSync: Bool { model.status.hasServerSyncAccount }
    private var isSynced: Bool { settings.syncEnabled || serverSync }

    var body: some View {
        Group {
            history
            memoryGroup
            capture
            paste
            YankSettingsGroup("Data") {
                YankSettingsToggle(.backups, isOn: Binding(get: { store.includesHistoryInBackups }, set: { enabled in
                    do {
                        try store.setIncludesHistoryInBackups(enabled)
                        backupError = nil
                    } catch {
                        backupError = "Could not change the Time Machine backup setting."
                    }
                }))
                if let backupError {
                    Text(backupError)
                        .foregroundStyle(Color.yankDanger)
                        .font(.system(size: TypeScale.control))
                        .padding(.horizontal, Space.lg)
                        .padding(.bottom, Space.md)
                }
                YankSettingsRow(.clearHistory) {
                    Button("Clear…", role: .destructive) { model.clearHistory() }
                }
            }
        }
        .sheet(item: $editor) { item in editApps(item) }
        .sheet(isPresented: $showingForgetRangeSheet) { forgetRangeSheet }
        .alert(pendingHistoryChange?.title ?? "", isPresented: Binding(
            get: { pendingHistoryChange != nil }, set: { if !$0 { pendingHistoryChange = nil } }
        ), presenting: pendingHistoryChange) { pending in
            Button("Cancel", role: .cancel) {}
            Button(pending.button, role: .destructive) {
                guard settings.historyLimitUpdatedAt == pending.stamp else { return }
                switch pending.change {
                case .limit(let limit): settings.setHistoryLimit(limit)
                case .retention(let minutes, _): settings.setRetentionMinutes(minutes)
                }
            }
        } message: { pending in
            switch pending.change {
            case .limit:
                Text(SyncCopy.historyLimitReduction(syncEnabled: settings.syncEnabled, serverSync: serverSync))
            case .retention(let minutes, let deleting):
                Text(SyncCopy.retentionReduction(minutes: minutes, deleting: deleting,
                                                 syncEnabled: settings.syncEnabled, serverSync: serverSync))
            }
        }
        .alert(pendingMemoryForget?.title ?? "", isPresented: Binding(
            get: { pendingMemoryForget != nil }, set: { if !$0 { pendingMemoryForget = nil } }
        ), presenting: pendingMemoryForget) { pending in
            Button("Cancel", role: .cancel) {}
            Button("Forget", role: .destructive) {
                confirmMemoryForget(pending)
            }
        } message: { pending in
            Text(pending.message(synced: isSynced))
        }
        .onChange(of: settings.historyLimitUpdatedAt) { pendingHistoryChange = nil }
        .onChange(of: model.settingsNavigation.request, initial: true) { _, _ in
            if model.settingsNavigation.selectedRow == "forgetTimeRange.sheet" {
                openForgetRangeSheet()
            }
        }
    }

    private var history: some View {
        YankSettingsGroup("History") {
            YankSettingsRow(.keep) {
                Picker(LauncherSetting.keep.name, selection: Binding(get: { settings.historyLimit }, set: { selectLimit($0) })) {
                    ForEach(HistoryLimit.allCases, id: \.self) { value in
                        Text(value.rawValue.formatted()).tag(value)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("\(SyncCopy.historyLimitScope(syncEnabled: settings.syncEnabled, serverSync: serverSync)) \(SyncCopy.protectedClips)")
            }
            YankSettingsRow(.expire) {
                Picker(LauncherSetting.expire.name, selection: Binding(get: { settings.retentionMinutes },
                                                                       set: { selectRetention($0) })) {
                    ForEach(SettingsDefaults.retentionChoices, id: \.self) { minutes in
                        Text(SyncCopy.retentionLabel(minutes: minutes)).tag(minutes)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help(SyncCopy.retentionCaption(syncEnabled: settings.syncEnabled, serverSync: serverSync))
            }
            YankSettingsToggle(.keepopen, isOn: saved(\.keepHistoryWindowOpen, in: settings))
            YankSettingsToggle(.remember, isOn: toggle(.remember))
            YankSettingsToggle(.spotlight, isOn: toggle(.spotlight))
                .disabled(settings.appLockEnabled)
                .help(settings.appLockEnabled
                      ? "Unavailable while Lock Yank is on."
                      : "Clips can contain passwords and tokens.")
            if FoundationModelEnricher.isAvailable {
                YankSettingsToggle(.tags, isOn: toggle(.tags))
            }
        }
    }

    private var memoryGroup: some View {
        let apps = memory.rememberedApps(in: store)
        return YankSettingsGroup("Memory") {
            YankSettingsToggle(.askHistory, isOn: toggle(.askHistory))
                .help("Questions in the launcher search memory on this Mac.")
            YankSettingsToggle(.rememberWorkedOnText, isOn: toggle(.rememberWorkedOnText))
                .disabled(!settings.askYourHistory)
                .help("Selection actions, translations, writing helpers and Grab Text.")
            YankSettingsRow(.forgetApp) {
                Menu("Choose App…") {
                    ForEach(apps) { app in
                        Button(app.name) {
                            pendingMemoryForget = .app(app)
                        }
                    }
                }
                .fixedSize()
                .disabled(apps.isEmpty)
                .help("Clips stay in clipboard history.")
            }
            YankSettingsRow(.forgetTimeRange) {
                Menu("Choose Range…") {
                    Button("Today") {
                        pendingMemoryForget = .today
                    }
                    Button("Last 7 days") {
                        pendingMemoryForget = .lastWeek
                    }
                    Divider()
                    Button("Choose Range…") {
                        openForgetRangeSheet()
                    }
                }
                .fixedSize()
                .help("Clips stay in clipboard history.")
            }
        }
    }

    private var capture: some View {
        YankSettingsGroup("Capture") {
            YankSettingsToggle(.capture, isOn: Binding(get: { settings.capturePaused }, set: { settings.setCapturePaused($0) }))
            YankSettingsRow(.apps) {
                Text("\(settings.excludedBundleIDs.count) apps")
                    .foregroundStyle(.secondary)
                Button("Edit…") { editor = .excluded }
                    .accessibilityLabel("Edit excluded apps")
            }
            YankSettingsRow(.short) {
                let minimum = 0
                let maximum = 500
                let step = 10
                let value = settings.minCaptureLength
                let label = value == minimum ? "Off" : "\(value.formatted()) characters"
                Text(label)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Stepper(LauncherSetting.short.name, value: saved(\.minCaptureLength, in: settings),
                        in: minimum...maximum, step: step)
                    .labelsHidden()
                    .accessibilityValue(label)
            }
            YankSettingsToggle(.forgetPrivateClips, isOn: saved(\.forgetPrivateClips, in: settings))
                .help("Keep one-time codes and private copies briefly on this Mac.")
            YankSettingsRow(.privateClipLifetime) {
                Picker(LauncherSetting.privateClipLifetime.name, selection: saved(\.privateClipLifetime, in: settings)) {
                    ForEach(ClipLifetime.allCases, id: \.self) { lifetime in
                        Text(lifetime.label).tag(lifetime)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!settings.forgetPrivateClips)
            }
        }
    }

    private var paste: some View {
        YankSettingsGroup("Paste") {
            YankSettingsRow(.paste) {
                YankSettingsPermission(permission: .accessibility, permissions: model.permissions,
                                       request: model.permissions.requestClipboardPaste)
            }
            .help("Without Accessibility, Yank copies the clip and you press ⌘V yourself.")
            YankSettingsToggle(.smartPaste, isOn: saved(\.smartPaste, in: settings))
                .help("Adapt links, tables, images and rich text to the app you paste into.")
            YankSettingsToggle(.click, isOn: saved(\.clickToPasteInQuickViews, in: settings))
            YankSettingsToggle(.caret, isOn: toggle(.caret))
            YankSettingsRow(.clean) {
                if settings.cleanPasteMode == .chosenApps {
                    Button("Edit Apps…") { editor = .cleanPaste }
                }
                Picker(LauncherSetting.clean.name, selection: saved(\.cleanPasteMode, in: settings)) {
                    ForEach(CleanPasteMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Shift-Return pastes the other version.")
            }
        }
    }

    private func toggle(_ id: LauncherSetting) -> Binding<Bool> {
        Binding(get: { id.value(in: settings) ?? false }, set: { enabled in
            if let error = id.set(enabled, settings: settings, store: store) {
                Log.app.warning("Could not change a clipboard setting: \(error, privacy: .public)")
            }
        })
    }

    private func editApps(_ item: AppEditor) -> some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text(item.title)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                switch item {
                case .excluded: CaptureExclusionSection(settings: settings)
                case .cleanPaste: cleanPasteApps
                }
            }
            Button("Done") { editor = nil }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(AppTheme.active.onAccent)
                .tint(AppTheme.active.color)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(Space.xxxl)
        .frame(width: 420, height: 300)
        .transaction { $0.disablesAnimations = true }
    }

    private var cleanPasteApps: some View {
        var seen = settings.cleanPasteApps
        let addableApps = store.items.sorted { $0.timestamp > $1.timestamp }.compactMap { item -> String? in
            guard let name = item.sourceApp, seen.insert(name).inserted else { return nil }
            return name
        }
        return VStack(alignment: .leading, spacing: Space.md) {
            if settings.cleanPasteApps.isEmpty {
                Text("No apps chosen.")
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(settings.cleanPasteApps.sorted(), id: \.self) { app in
                    YankSettingsRow(app, title: app) {
                        Button("Remove") {
                            settings.cleanPasteApps.remove(app)
                            settings.save()
                        }
                        .accessibilityLabel("Stop cleaning text from \(app)")
                    }
                    YankSettingsRule()
                }
            }
            Menu("Add App…") {
                ForEach(addableApps, id: \.self) { name in
                    Button(name) {
                        settings.cleanPasteApps.insert(name)
                        settings.save()
                    }
                }
            }
            .fixedSize()
            .disabled(addableApps.isEmpty)
            if addableApps.isEmpty {
                Text("Copy something from another app to add it.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func selectLimit(_ value: HistoryLimit) {
        let items = settings.syncEnabled || serverSync ? nil : store.items
        switch HistoryLimitChange.requested(value, current: settings.historyLimit, items: items) {
        case .unchanged: break
        case .apply(let limit): settings.setHistoryLimit(limit)
        case .confirm(let limit):
            pendingHistoryChange = PendingHistoryChange(change: .limit(limit), stamp: settings.historyLimitUpdatedAt)
        }
    }

    private func selectRetention(_ value: Int) {
        switch RetentionChange.requested(value, current: settings.retentionMinutes, items: store.items,
                                         syncEnabled: settings.syncEnabled || serverSync, now: Date()) {
        case .unchanged: break
        case .apply(let minutes): settings.setRetentionMinutes(minutes)
        case .confirm(let minutes, let deleting):
            pendingHistoryChange = PendingHistoryChange(change: .retention(minutes, deleting: deleting),
                                                        stamp: settings.historyLimitUpdatedAt)
        }
    }

    private enum AppEditor: String, Identifiable {
        case excluded, cleanPaste

        var id: String { rawValue }

        var title: String {
            switch self {
            case .excluded: "Never keep copies from"
            case .cleanPaste: "Clean text from these apps"
            }
        }
    }

    private struct PendingHistoryChange {
        enum Change {
            case limit(HistoryLimit)
            case retention(Int, deleting: Int?)
        }

        let change: Change
        let stamp: Date

        var title: String {
            switch change {
            case .limit: "Reduce history limit?"
            case .retention(let minutes, _): SyncCopy.retentionReductionTitle(minutes: minutes)
            }
        }

        var button: String {
            switch change {
            case .limit: "Reduce & Delete"
            case .retention: "Delete clips"
            }
        }
    }

    private var forgetRangeSheet: some View {
        let isValid = forgetRangeStart <= forgetRangeEnd
        return VStack(alignment: .leading, spacing: Space.xl) {
            Text("Forget a time range")
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .leading, horizontalSpacing: Space.lg, verticalSpacing: Space.md) {
                GridRow {
                    Text("From")
                    DatePicker("From", selection: $forgetRangeStart, in: ...Date.now, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
                GridRow {
                    Text("To")
                    DatePicker("To", selection: $forgetRangeEnd, in: ...Date.now, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
            }
            .font(.system(size: TypeScale.body))
            Text(isSynced
                 ? "Clips stay in clipboard history. Applies to all synced devices."
                 : "Clips stay in clipboard history.")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(.secondary)
            HStack(spacing: Space.md) {
                Spacer()
                Button("Cancel") { showingForgetRangeSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Forget", role: .destructive) {
                    let start = forgetRangeStart
                    let end = forgetRangeEnd
                    showingForgetRangeSheet = false
                    applyMemoryForget(
                        message: "Forgot memory in range",
                        token: memory.forgetRange(from: start, to: end)
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.yankDanger)
                .disabled(!isValid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xxxl)
        .frame(width: 380)
        .transaction { $0.disablesAnimations = true }
    }

    private func openForgetRangeSheet() {
        let now = Date.now
        forgetRangeStart = Calendar.current.startOfDay(for: now)
        forgetRangeEnd = now
        showingForgetRangeSheet = true
    }

    private func confirmMemoryForget(_ pending: PendingMemoryForget) {
        let now = Date.now
        switch pending {
        case let .app(app):
            applyMemoryForget(
                message: "Forgot memory from \(app.name)",
                token: memory.forgetApp(name: app.name, bundleID: app.bundleID, now: now)
            )
        case .today:
            let start = Calendar.current.startOfDay(for: now)
            applyMemoryForget(
                message: "Forgot today’s memory",
                token: memory.forgetRange(from: start, to: now, now: now)
            )
        case .lastWeek:
            let start = now.addingTimeInterval(-Self.lastWeekDays * Self.secondsPerDay)
            applyMemoryForget(
                message: "Forgot last 7 days of memory",
                token: memory.forgetRange(from: start, to: now, now: now)
            )
        }
    }

    private func applyMemoryForget(message: String, token: HistoryMemoryLibrary.BulkUndoToken?) {
        guard let token else {
            model.showMemoryFeedback("Could not forget memory")
            return
        }
        model.showMemoryFeedback(message, undo: { [memory] in
            memory.undo(token)
        })
    }

    private enum PendingMemoryForget {
        case app(HistoryMemory.RememberedApp)
        case today
        case lastWeek

        var title: String {
            switch self {
            case let .app(app): "Forget memory from \(app.name)?"
            case .today: "Forget today’s memory?"
            case .lastWeek: "Forget the last 7 days of memory?"
            }
        }

        func message(synced: Bool) -> String {
            let base = switch self {
            case let .app(app):
                "Yank will stop using items from \(app.name) to answer questions. Clips stay in clipboard history."
            case .today:
                "Yank will stop using items from today to answer questions. Clips stay in clipboard history."
            case .lastWeek:
                "Yank will stop using items from the last 7 days to answer questions. Clips stay in clipboard history."
            }
            return synced ? "\(base) This applies to all synced devices." : base
        }
    }
}

struct YankSettingsPermission: View {
    let permission: YankPermission
    let permissions: YankPermissions
    var request: (() -> Void)? = nil

    var body: some View {
        switch permissions.state(for: permission) {
        case .allowed:
            Label("Allowed", systemImage: "checkmark")
                .foregroundStyle(Color.yankSuccess)
        case .waiting:
            Text(permissions.waitingMessage(for: permission)).foregroundStyle(.secondary)
        case .askedOnFirstUse:
            Text("Run Apple Shortcuts or open browser tabs to allow access.").foregroundStyle(.secondary)
        case .needed:
            Button("Allow…") {
                if let request {
                    request()
                } else {
                    Task { _ = await permissions.request(permission) }
                }
            }
            .accessibilityLabel("Allow \(permission.name)")
        }
    }
}
