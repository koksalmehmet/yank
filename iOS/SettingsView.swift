// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

struct SettingsView: View {
    var store: ClipStore
    @Bindable var settings: IOSSettings
    var syncRuntime: IOSAppRuntime? = nil
    var syncSettingsRequest = 0
    var onReviewSetup: (() -> Void)? = nil

    @State private var showSync = false
    @State private var showClearConfirm = false
    @State private var historyLimitConfirmation = HistoryLimitConfirmation()
    @State private var retentionConfirmation = RetentionConfirmation()
    @State private var wordmarkPulse = 0
    @State private var settingsSearch = ""
    @State private var showLockUnavailable = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var checkmarkSize: CGFloat = TypeScale.caption

    private var usesServerSync: Bool { settings.syncRoute == .yourServer }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        NavigationStack {
            Form {
                if showsAnySettings {
                    if shows(Self.generalKeywords) { generalSection }
                    if shows(Self.privacyKeywords) { privacySection }
                    if shows(Self.syncKeywords) { syncSection }
                    if let syncRuntime, shows(Self.libraryKeywords) {
                        librarySection(syncRuntime)
                    }
                    if shows(Self.historyKeywords) { historySection }
                    if shows(Self.dataKeywords) { dataSection }
                    if shows(Self.aboutKeywords) { aboutSection }
                } else {
                    ContentUnavailableView.search(text: settingsSearch)
                }
            }
            .searchable(text: $settingsSearch, prompt: "Search settings")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showSync) {
                IOSSyncSettingsPage(store: store, settings: settings, runtime: syncRuntime)
            }
            .onChange(of: syncSettingsRequest, initial: true) { _, request in
                if request != 0 { showSync = true }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .animation(IOSMotion.state(reduceMotion), value: settings.themeID)
            .animation(IOSMotion.state(reduceMotion), value: settings.foregroundCaptureMode)
            .animation(IOSMotion.state(reduceMotion), value: settings.appLockEnabled)
        }
        .overlay {
            if IOSAppLock.shared.isLocked {
                IOSAppLockOverlay(
                    theme: settings.theme,
                    isAuthenticating: IOSAppLock.shared.isAuthenticating,
                    errorMessage: IOSAppLock.shared.errorMessage
                ) {
                    Task { await IOSAppLock.shared.unlock() }
                }
            }
        }
        .interactiveDismissDisabled(
            syncRuntime?.serverSync?.recoveryKey != nil
                || syncRuntime?.serverSync?.keyChange != nil
        )
        .alert("Lock Yank", isPresented: $showLockUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Set a passcode in Settings to unlock Yank.")
        }
    }

    private static let generalKeywords = "General Accent colour Haptics Clipboard access Ask Next Time Check When Yank Opens Only When I Ask Pause capture Set up keyboard & capture"
    private static let privacyKeywords = "Privacy Lock Yank Require after"
    private static let syncKeywords = "Sync Off iCloud Your server"
    private static let libraryKeywords = "Snippets & Quicklinks Snippets Quicklinks Launcher library"
    private static let historyKeywords = "History Clipboard Keep limit Auto-delete Spotlight Indexing"
    private static let dataKeywords = "Data Include History in Device Backups Clear History backup"
    private static let aboutKeywords = "About version GitHub Privacy Policy Report an Issue"

    private func shows(_ keywords: String) -> Bool {
        let query = settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return keywords.localizedStandardContains(query)
    }

    private var showsAnySettings: Bool {
        shows(Self.generalKeywords)
            || shows(Self.privacyKeywords)
            || shows(Self.syncKeywords)
            || (syncRuntime != nil && shows(Self.libraryKeywords))
            || shows(Self.historyKeywords)
            || shows(Self.dataKeywords)
            || shows(Self.aboutKeywords)
    }

    // MARK: - General

    private static let accentSwatchSize: CGFloat = 26

    private var generalSection: some View {
        Section("General") {
            VStack(alignment: .leading, spacing: Space.sm) {
                Text("Accent")
                    .font(.yank(.body))
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: ControlTarget.touch), spacing: Space.xs)],
                    spacing: Space.xs
                ) {
                    ForEach(AppTheme.allCases) { theme in
                        accentSwatch(theme)
                    }
                }
                .padding(.vertical, Space.xxs)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Accent colour")

            Toggle("Haptics", isOn: Binding(
                get: { settings.hapticsEnabled },
                set: { enabled in
                    settings.hapticsEnabled = enabled
                    IOSMotion.lightImpact(enabled: enabled)
                }
            ))

            Picker(
                "Clipboard access",
                selection: Binding(
                    get: { settings.foregroundCaptureMode },
                    set: { settings.setForegroundCaptureMode($0) }
                )
            ) {
                ForEach(IOSForegroundCaptureMode.settingsChoices) { mode in
                    Text(mode.choiceTitle).tag(mode)
                }
            }
            .disabled(settings.storageUnavailable)

            Toggle("Pause capture", isOn: Binding(
                get: { settings.foregroundCaptureMode == .explicitOnly },
                set: { enabled in
                    settings.setForegroundCaptureMode(enabled ? .explicitOnly : .automatic)
                }
            ))
            .disabled(settings.storageUnavailable)

            if let onReviewSetup {
                Button("Set up keyboard & capture") {
                    dismiss()
                    onReviewSetup()
                }
            }
        }
    }

    private func accentSwatch(_ theme: AppTheme) -> some View {
        let selected = settings.themeID == theme.id
        return Button { selectTheme(theme) } label: {
            Circle()
                .fill(theme.color)
                .frame(width: Self.accentSwatchSize, height: Self.accentSwatchSize)
                .overlay(
                    Circle().strokeBorder(Color.yankStrongSwatchBorder, lineWidth: selected ? 2.5 : 0)
                )
                .overlay(
                    Image(systemName: "checkmark")
                        .font(.system(size: checkmarkSize, weight: .bold))
                        .foregroundStyle(theme.onAccent)
                        .opacity(selected ? 1 : 0)
                )
                .scaleEffect(selected && !reduceMotion ? 1.10 : 1)
                .frame(minWidth: ControlTarget.touch, maxWidth: .infinity, minHeight: ControlTarget.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .animation(IOSMotion.snappy(reduceMotion), value: settings.themeID)
    }

    // MARK: - Privacy

    private var privacySection: some View {
        Section("Privacy") {
            Toggle("Lock Yank", isOn: Binding(
                get: { settings.appLockEnabled },
                set: { enabled in
                    if enabled {
                        guard IOSAppLock.shared.deviceAuthenticationIsAvailable() else {
                            showLockUnavailable = true
                            return
                        }
                        settings.appLockEnabled = true
                        if settings.spotlightIndexing {
                            settings.spotlightIndexing = false
                        }
                        IOSAppLock.shared.applySettings(enabled: true, timeout: settings.appLockTimeout)
                    } else {
                        Task { @MainActor in
                            if await IOSAppLock.shared.authenticateToDisable() {
                                settings.appLockEnabled = false
                                IOSAppLock.shared.applySettings(enabled: false, timeout: settings.appLockTimeout)
                                store.publishPinnedWidgetProjection()
                            }
                        }
                    }
                }
            ))
            .disabled(settings.storageUnavailable)

            if settings.appLockEnabled {
                Picker("Require after", selection: Binding(
                    get: { settings.appLockTimeout },
                    set: { timeout in
                        settings.appLockTimeout = timeout
                        IOSAppLock.shared.applySettings(enabled: settings.appLockEnabled, timeout: timeout)
                    }
                )) {
                    ForEach(AppLockTimeout.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .disabled(settings.storageUnavailable)
            }
        }
    }

    // MARK: - Sync

    private var syncSection: some View {
        Section {
            NavigationLink {
                IOSSyncSettingsPage(store: store, settings: settings, runtime: syncRuntime)
            } label: {
                HStack {
                    Text("Sync")
                    Spacer()
                    Text(settings.syncRoute.label)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Library

    private func librarySection(_ runtime: IOSAppRuntime) -> some View {
        Section {
            NavigationLink {
                IOSLauncherLibraryView(store: runtime.library, theme: settings.theme, history: store)
            } label: {
                Label("Snippets & Quicklinks", systemImage: "books.vertical")
            }
        }
    }

    // MARK: - History

    private var historySection: some View {
        Group {
        Section {
            Picker("Keep", selection: Binding(
                get: { settings.historyLimit },
                set: { selectHistoryLimit($0) }
            )) {
                ForEach(HistoryLimit.allCases, id: \.self) { tier in
                    Text("\(tier.label) · \(tier.subtitle)").tag(tier)
                }
            }
            .confirmationDialog(
                "Reduce History Limit?",
                isPresented: Binding(
                    get: { historyLimitConfirmation.isConfirming },
                    set: { if !$0 { historyLimitConfirmation.cancel() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Reduce & Delete", role: .destructive) {
                    if let tier = historyLimitConfirmation.confirm() {
                        settings.setHistoryLimit(tier)
                    }
                }
                Button("Cancel", role: .cancel) { historyLimitConfirmation.cancel() }
            } message: {
                Text(SyncCopy.historyLimitReduction(syncEnabled: settings.syncEnabled, serverSync: usesServerSync))
            }
        } header: {
            Text("History")
        } footer: {
            Text("\(SyncCopy.protectedClips) \(SyncCopy.historyLimitScope(syncEnabled: settings.syncEnabled, serverSync: usesServerSync))")
        }

        Section {
            Picker("Auto-delete", selection: Binding(
                get: { settings.retentionMinutes },
                set: { selectRetentionMinutes($0) }
            )) {
                ForEach(SettingsDefaults.retentionChoices, id: \.self) { minutes in
                    Text(SyncCopy.retentionLabel(minutes: minutes)).tag(minutes)
                }
            }
            .confirmationDialog(
                SyncCopy.retentionReductionTitle(minutes: retentionConfirmation.pending?.minutes ?? 0),
                isPresented: Binding(
                    get: { retentionConfirmation.isConfirming },
                    set: { if !$0 { retentionConfirmation.cancel() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Clips", role: .destructive) {
                    if let minutes = retentionConfirmation.confirm() {
                        settings.setRetentionMinutes(minutes)
                    }
                }
                Button("Cancel", role: .cancel) { retentionConfirmation.cancel() }
            } message: {
                if let pending = retentionConfirmation.pending {
                    Text(SyncCopy.retentionReduction(
                        minutes: pending.minutes,
                        deleting: pending.deleting,
                        syncEnabled: settings.syncEnabled,
                        serverSync: usesServerSync
                    ))
                }
            }
        } footer: {
            Text(SyncCopy.retentionCaption(syncEnabled: settings.syncEnabled, serverSync: usesServerSync))
        }

        Section {
            Toggle("Spotlight Indexing", isOn: Binding(
                get: { settings.spotlightIndexing && !settings.appLockEnabled },
                set: { newValue in
                    guard !settings.appLockEnabled else {
                        settings.spotlightIndexing = false
                        SpotlightIndexer.setAppLockEnabled(true)
                        return
                    }
                    settings.spotlightIndexing = newValue
                    if newValue {
                        SpotlightIndexer.index(store.items)
                    } else {
                        SpotlightIndexer.clear()
                    }
                }
            ))
            .disabled(settings.appLockEnabled)
        } footer: {
            if settings.appLockEnabled {
                Text("Spotlight indexing is off while Lock Yank is on.")
            }
        }
        }
        .onChange(of: settings.historyLimit) { _, _ in store.enforceRetentionAndLimit() }
        .onChange(of: settings.retentionMinutes) { _, _ in
            retentionConfirmation.cancel()
            store.enforceRetentionAndLimit()
        }
    }

    // MARK: - Data

    private var dataSection: some View {
        Section {
            Toggle("Include History in Device Backups", isOn: $settings.includeHistoryInBackups)
            Button("Clear History", role: .destructive) { showClearConfirm = true }
                .confirmationDialog(
                    SyncCopy.clearHistoryTitle(syncEnabled: settings.syncEnabled, serverSync: usesServerSync),
                    isPresented: $showClearConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Clear History", role: .destructive) {
                        IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                        store.clear()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text([
                        usesServerSync
                            ? "This permanently deletes every clip on \(IOSDeviceWords.onThisDevice). Clips \(IOSDeviceWords.onThisDevice) knows about will also be deleted from other devices as they sync."
                            : SyncCopy.clearHistoryMessage(syncEnabled: settings.syncEnabled),
                        HeldClipsNotice.clearWarning(count: store.heldClipCount)
                    ].compactMap { $0 }.joined(separator: " "))
                }
        } header: {
            Text("Data")
        } footer: {
            let backup = usesServerSync
                ? "Off by default. Rejoin your server sync account to restore synced clips. iOS treats this as a request and may still include the files."
                : SyncCopy.backupFooter(syncEnabled: settings.syncEnabled)
            Text("\(store.items.count) clips on this device. \(backup)")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section("About") {
            HStack {
                YankWordmark(size: 20, dotColor: settings.theme.color, pulseTrigger: wordmarkPulse)
                Spacer()
                Text(appVersion)
                    .foregroundStyle(.secondary)
            }
            Link("GitHub", destination: URL(string: "https://github.com/koksalmehmet/yank")!)
            Link("Privacy Policy", destination: YankLinks.privacyPolicy)
            Link("Report an Issue", destination: URL(string: "https://github.com/koksalmehmet/yank/issues/new")!)
        }
    }

    private func selectTheme(_ theme: AppTheme) {
        IOSMotion.selectionFeedback(enabled: settings.hapticsEnabled)
        wordmarkPulse &+= 1
        withAnimation(IOSMotion.state(reduceMotion)) { settings.themeID = theme.id }
    }

    private func selectHistoryLimit(_ tier: HistoryLimit) {
        guard let applied = historyLimitConfirmation.select(
            tier,
            current: settings.historyLimit,
            items: store.items
        ) else { return }
        settings.setHistoryLimit(applied)
    }

    private func selectRetentionMinutes(_ minutes: Int) {
        guard let applied = retentionConfirmation.select(
            minutes,
            current: settings.retentionMinutes,
            items: store.items,
            syncEnabled: settings.syncRoute != .off
        ) else { return }
        settings.setRetentionMinutes(applied)
    }
}
