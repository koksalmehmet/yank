// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct YankSettingsHistory: View {
    let model: YankWindowModel

    private static let minimumLengthRange = 0...500
    private static let minimumLengthStep = 10
    private static let excludedNamesWidth: CGFloat = 240
    private static let secondsPerDay: TimeInterval = 86_400
    private static let lastWeekDays: TimeInterval = 7

    @State private var pendingHistoryChange: PendingHistoryChange?
    @State private var pendingMemoryForget: PendingMemoryForget?
    @State private var showingForgetRangeSheet = false
    @State private var forgetRangeStart = Calendar.current.startOfDay(for: .now)
    @State private var forgetRangeEnd = Date.now
    @State private var editingExcludedApps = false
    @State private var confirmRemovingSources = false
    @State private var sourceRemovalFailed = false
    @Environment(\.yankSettingsHighlight) private var highlighted

    private var settings: SettingsManager { model.settings }
    private var store: ClipboardStore { model.store }
    private var memory: HistoryMemory { model.launcher.historyMemory }
    private var serverSync: Bool { model.status.hasServerSyncAccount }
    private var isSynced: Bool { settings.syncEnabled || serverSync }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            keepFor
            YankSettingsToggle(.capture, isOn: Binding(
                get: { settings.capturePaused }, set: { settings.setCapturePaused($0) }
            ))
            YankSettingsRow(.apps) {
                Text(excludedSummary)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: Self.excludedNamesWidth, alignment: .trailing)
                    .lineLimit(1)
                    .help(excludedNames)
                Button("Edit…") { editingExcludedApps = true }
                    .accessibilityLabel("Edit excluded apps")
            }
            YankSettingsToggle(.forgetPrivateClips, isOn: saved(\.forgetPrivateClips, in: settings))
            Text(settings.forgetPrivateClips
                 ? "Copies marked private and detected one-time codes expire on this Mac."
                 : "Yank skips copies marked private. One-time codes follow the history limit.")
                .font(.yankBody(TypeScale.control))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, Space.md)
            if settings.forgetPrivateClips {
                YankSettingsRow(.privateClipLifetime) {
                    Picker(LauncherSetting.privateClipLifetime.name, selection: saved(\.privateClipLifetime, in: settings)) {
                        ForEach(ClipLifetime.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if settings.askYourHistory { forget }
            YankSettingsDisclosure(.clipboard, navigation: model.settingsNavigation) {
                sourcePreference
                minimumLength
                autoClear
                YankSettingsToggle(.cleanLinks, isOn: Binding(get: { settings.cleanLinks },
                                                              set: { settings.setCleanLinks($0) }))
            }
            Button("Clear history…", role: .destructive) { model.clearHistory() }
                .padding(.vertical, Space.lg)
                .background(highlighted == LauncherSetting.clearHistory.rawValue ? Color.yankTint : .clear)
                .id(LauncherSetting.clearHistory.rawValue)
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
        YankSettingsRow(.expire) {
            Picker(LauncherSetting.expire.name, selection: Binding(
                get: { KeepFor.migrated(fromMinutes: settings.retentionMinutes) }, set: { selectRetention($0) }
            )) {
                ForEach(KeepFor.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help(SyncCopy.retentionCaption(syncEnabled: settings.syncEnabled, serverSync: serverSync))
        }
    }

    private var minimumLength: some View {
        let length = settings.minCaptureLength
        let value = length == 0 ? "Off" : "\(length.formatted()) characters"
        return YankSettingsRow(.short) {
            Text(value)
                .monospacedDigit()
                .accessibilityHidden(true)
            Stepper(LauncherSetting.short.name, value: saved(\.minCaptureLength, in: settings),
                    in: Self.minimumLengthRange, step: Self.minimumLengthStep)
                .labelsHidden()
                .fixedSize()
                .accessibilityValue(value)
        }
    }

    private var autoClear: some View {
        let current = settings.autoClearSeconds
        let choices = SettingsManager.autoClearChoices.contains(current)
            ? SettingsManager.autoClearChoices : (SettingsManager.autoClearChoices + [current]).sorted()
        return YankSettingsRow(.autoClear) {
            Picker(LauncherSetting.autoClear.name, selection: Binding(get: { settings.autoClearSeconds },
                                                                      set: { settings.setAutoClearSeconds($0) })) {
                ForEach(choices, id: \.self) { Text(SettingsManager.autoClearLabel($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var excludedSummary: String {
        let count = settings.excludedBundleIDs.count
        if count == 0 { return "None" }
        return count > 2 ? "\(count) apps" : excludedNames
    }

    private var excludedNames: String {
        settings.excludedBundleIDs
            .map(CaptureExclusionSection.appName(for:))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .joined(separator: ", ")
    }

    @ViewBuilder
    private var sourcePreference: some View {
        YankSettingsToggle(.rememberClipSources, isOn: Binding(
            get: { settings.rememberClipSources },
            set: { enabled in
                if enabled {
                    changeSourcePreference(true)
                } else {
                    confirmRemovingSources = true
                }
            }
        ))
        .alert("Stop remembering clip sources?", isPresented: $confirmRemovingSources) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off", role: .destructive) { changeSourcePreference(false) }
        } message: {
            Text("Yank will remove saved web addresses and file paths from this Mac. Your clips stay in history. Synced copies stay on your other devices and services.")
        }
        .alert("Some saved locations may remain on disk", isPresented: $sourceRemovalFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Recording stays off until Yank can remove the saved locations. Yank will retry when you open it or turn recording back on.")
        }
        Text("Save web addresses and file paths so you can reopen the original.")
            .font(.yankBody(TypeScale.control))
            .foregroundStyle(Color.yankTextTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, Space.md)
    }

    private func changeSourcePreference(_ enabled: Bool) {
        if !enabled { settings.setRememberClipSources(false) }
        do {
            try store.setRememberClipSources(enabled)
            if enabled { settings.setRememberClipSources(true) }
        } catch {
            sourceRemovalFailed = true
        }
    }

    @ViewBuilder
    private var forget: some View {
        let apps = memory.rememberedApps(in: store)
        YankSettingsRow(.forgetApp, title: "Ask your history") {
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
            .accessibilityHint("Forgotten items stay in clipboard history.")
        }
        Text("Forget items used to answer questions. Clips stay in clipboard history.")
            .font(.yankBody(TypeScale.control))
            .foregroundStyle(Color.yankTextTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, Space.md)
    }

    private var excludedAppsSheet: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text(LauncherSetting.apps.name)
                .font(.yankHeading(TypeScale.title))
                .tracking(-TypeScale.title * 0.02)
                .accessibilityAddTraits(.isHeader)
            CaptureExclusionSection(settings: settings)
        }
        .padding(Space.xxxl)
        .frame(width: 420, height: 300)
        .transaction { $0.disablesAnimations = true }
    }

    private func selectRetention(_ choice: KeepFor) {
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
                .font(.yankHeading(TypeScale.title))
                .tracking(-TypeScale.title * 0.02)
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
