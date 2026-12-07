// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsHistory: View {
    let model: YankWindowModel

    private static let secondsPerDay: TimeInterval = 86_400
    private static let lastWeekDays: TimeInterval = 7

    @State private var pendingHistoryChange: PendingHistoryChange?
    @State private var pendingMemoryForget: PendingMemoryForget?
    @State private var showingForgetRangeSheet = false
    @State private var forgetRangeStart = Calendar.current.startOfDay(for: .now)
    @State private var forgetRangeEnd = Date.now
    @State private var editingExcludedApps = false
    @Environment(\.yankSettingsHighlight) private var highlighted

    private var settings: SettingsManager { model.settings }
    private var store: ClipboardStore { model.store }
    private var memory: HistoryMemory { model.launcher.historyMemory }
    private var serverSync: Bool { model.status.hasServerSyncAccount }
    private var isSynced: Bool { settings.syncEnabled || serverSync }

    var body: some View {
        Group {
            YankSettingsGroup {
                keepFor
                YankSettingsToggle(.forgetPrivateClips, isOn: saved(\.forgetPrivateClips, in: settings))
                autoClear
                YankSettingsToggle(.cleanLinks, isOn: Binding(get: { settings.cleanLinks },
                                                              set: { settings.setCleanLinks($0) }))
                YankSettingsRow(.apps) {
                    Text(excludedSummary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Edit…") { editingExcludedApps = true }
                        .accessibilityLabel("Edit apps Yank never keeps from")
                }
                YankSettingsToggle(.capture, isOn: Binding(get: { settings.capturePaused }, set: { settings.setCapturePaused($0) }))
                if settings.askYourHistory { forget }
            }
            YankSettingsGroup {
                Button("Clear history…", role: .destructive) { model.clearHistory() }
                    .id(LauncherSetting.clearHistory.rawValue)
                    .listRowBackground(highlighted == LauncherSetting.clearHistory.rawValue
                                       ? AppTheme.active.selectionFill : nil)
            }
        }
        .sheet(isPresented: $editingExcludedApps) { excludedAppsSheet }
        .sheet(isPresented: $showingForgetRangeSheet) { forgetRangeSheet }
        .alert(pendingHistoryChange?.title ?? "", isPresented: Binding(
            get: { pendingHistoryChange != nil }, set: { if !$0 { pendingHistoryChange = nil } }
        ), presenting: pendingHistoryChange) { pending in
            Button("Cancel", role: .cancel) {}
            Button(pending.button, role: .destructive) {
                guard settings.historyLimitUpdatedAt == pending.stamp else { return }
                settings.setRetentionMinutes(pending.minutes)
            }
        } message: { pending in
            Text(SyncCopy.retentionReduction(minutes: pending.minutes, deleting: pending.deleting,
                                             syncEnabled: settings.syncEnabled, serverSync: serverSync))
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

    private var keepFor: some View {
        let current = KeepFor.migrated(fromMinutes: settings.retentionMinutes)
        return YankSettingsRow(.expire) {
            Picker(LauncherSetting.expire.name, selection: Binding(get: { current }, set: { selectRetention($0) })) {
                ForEach(KeepFor.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help(SyncCopy.retentionCaption(syncEnabled: settings.syncEnabled, serverSync: serverSync))
        }
    }

    private var autoClear: some View {
        let current = settings.autoClearSeconds
        let choices = SettingsManager.autoClearChoices.contains(current)
            ? SettingsManager.autoClearChoices : (SettingsManager.autoClearChoices + [current]).sorted()
        return YankSettingsRow(.autoClear) {
            Picker(LauncherSetting.autoClear.name, selection: Binding(get: { current },
                                                                      set: { settings.setAutoClearSeconds($0) })) {
                ForEach(choices, id: \.self) { Text(SettingsManager.autoClearLabel($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var excludedSummary: String {
        settings.excludedBundleIDs
            .map(CaptureExclusionSection.appName(for:))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .joined(separator: ", ")
    }

    private var forget: some View {
        let apps = memory.rememberedApps(in: store)
        return YankSettingsRow(.forgetApp, title: "Forget memory") {
            Menu("Forget…") {
                if !apps.isEmpty {
                    Menu("An app") {
                        ForEach(apps) { app in
                            Button(app.name) { pendingMemoryForget = .app(app) }
                        }
                    }
                }
                Button("Today") { pendingMemoryForget = .today }
                Button("Last 7 days") { pendingMemoryForget = .lastWeek }
                Button("Choose range…") { openForgetRangeSheet() }
            }
            .fixedSize()
            .help("Clips stay in clipboard history.")
        }
    }

    private var excludedAppsSheet: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text(LauncherSetting.apps.name)
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ScrollView { CaptureExclusionSection(settings: settings) }
            Button("Done") { editingExcludedApps = false }
                .buttonStyle(.borderedProminent)
                .tint(Color.yankAmber)
                .foregroundStyle(Color.yankAmberInk)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(Space.xxxl)
        .frame(width: 420, height: 300)
        .transaction { $0.disablesAnimations = true }
    }

    private func selectRetention(_ choice: KeepFor) {
        if settings.historyLimit != .unlimited { settings.setHistoryLimit(.unlimited) }
        switch RetentionChange.requested(choice.minutes, current: settings.retentionMinutes, items: store.items,
                                         syncEnabled: settings.syncEnabled || serverSync, now: Date()) {
        case .unchanged: break
        case .apply(let minutes): settings.setRetentionMinutes(minutes)
        case .confirm(let minutes, let deleting):
            pendingHistoryChange = PendingHistoryChange(minutes: minutes, deleting: deleting,
                                                        stamp: settings.historyLimitUpdatedAt)
        }
    }

    private struct PendingHistoryChange {
        let minutes: Int
        let deleting: Int?
        let stamp: Date

        var title: String { SyncCopy.retentionReductionTitle(minutes: minutes) }
        let button = "Delete clips"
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
