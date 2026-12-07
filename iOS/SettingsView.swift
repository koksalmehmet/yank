// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import LocalAuthentication
import SwiftUI

struct SettingsView: View {
    var store: ClipStore
    @Bindable var settings: IOSSettings
    var syncRuntime: IOSAppRuntime? = nil
    var syncSettingsRequest = 0
    /// Called after a device was added or clips were restored, with the words to show.
    var onDevicesChanged: (String) -> Void = { _ in }

    private enum DeviceScreen: String, Identifiable {
        case addDevice
        case scanToApprove
        case recoveryKey

        var id: String { rawValue }
    }

    @State private var showSync = false
    @State private var showClearConfirm = false
    @State private var retentionConfirmation = RetentionConfirmation()
    @State private var showLockUnavailable = false
    @State private var deviceScreen: DeviceScreen?
    @State private var screenAwaitingServerMove: DeviceScreen?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var usesServerSync: Bool { settings.syncRoute == .yourServer }

    private var server: ServerSyncController? { syncRuntime?.serverSync }

    private var serverAccountIsActive: Bool {
        guard let server else { return false }
        if case .active = server.accountStatus { return true }
        return false
    }

    private var keyboardIsOn: Bool {
        AppGroupContainer.keyboardSeen || settings.confirmedCaptureMethods.contains(.keyboard)
    }

    var body: some View {
        NavigationStack {
            Form {
                generalSection
                historySection
                devicesSection
                Section {
                    NavigationLink("About Yank") { AboutPage(settings: settings) }
                }
            }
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
        .confirmationDialog(
            "Move sync to your server?",
            isPresented: Binding(
                get: { screenAwaitingServerMove != nil },
                set: { if !$0 { screenAwaitingServerMove = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Continue") {
                deviceScreen = screenAwaitingServerMove
                screenAwaitingServerMove = nil
            }
            Button("Cancel", role: .cancel) { screenAwaitingServerMove = nil }
        } message: {
            Text("Sync moves from iCloud to your server. Clips stay on \(IOSDeviceWords.onThisDevice) until the server account is set up.")
        }
        .fullScreenCover(item: $deviceScreen) { screen in
            if let syncRuntime {
                switch screen {
                case .addDevice:
                    IOSAddDeviceView(
                        runtime: syncRuntime,
                        settings: settings,
                        close: { deviceScreen = nil },
                        finished: { result in
                            switch result {
                            case .deviceAdded: finishDevices("Device added")
                            case .accountCreated:
                                deviceScreen = nil
                                showSync = true
                            }
                        }
                    )
                case .scanToApprove:
                    if let server {
                        IOSApproveScanView(
                            server: server,
                            close: { deviceScreen = nil },
                            started: {
                                deviceScreen = nil
                                showSync = true
                            }
                        )
                    }
                case .recoveryKey:
                    IOSRecoveryKeyView(
                        runtime: syncRuntime,
                        settings: settings,
                        close: { deviceScreen = nil },
                        restored: { finishDevices("Clips restored") }
                    )
                }
            }
        }
    }

    // MARK: - General

    private var generalSection: some View {
        Section {
            Button {
                AppSettingsLink.openAppSettings()
            } label: {
                LabeledContent("Yank keyboard") {
                    HStack(spacing: Space.sm) {
                        Text(keyboardIsOn ? "On" : "Off")
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .foregroundStyle(.primary)

            Toggle(lockTitle, isOn: lockBinding)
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

            NavigationLink {
                CaptureModePage(settings: settings)
            } label: {
                LabeledContent("Capture from clipboard", value: settings.foregroundCaptureMode.choiceTitle)
            }
        } header: {
            sectionTitle("General")
        }
    }

    private var lockTitle: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        switch context.biometryType {
        case .faceID: return "Require Face ID"
        case .touchID: return "Require Touch ID"
        case .opticID: return "Require Optic ID"
        default: return "Require passcode"
        }
    }

    private var lockBinding: Binding<Bool> {
        Binding(
            get: { settings.appLockEnabled },
            set: { enabled in
                if enabled {
                    guard IOSAppLock.shared.deviceAuthenticationIsAvailable() else {
                        showLockUnavailable = true
                        return
                    }
                    settings.appLockEnabled = true
                    IOSAppLock.shared.applySettings(enabled: true, timeout: settings.appLockTimeout)
                } else {
                    Task { @MainActor in
                        if await IOSAppLock.shared.authenticateToDisable() {
                            settings.appLockEnabled = false
                            IOSAppLock.shared.applySettings(enabled: false, timeout: settings.appLockTimeout)
                        }
                    }
                }
            }
        )
    }

    // MARK: - History

    private var historySection: some View {
        Section {
            Picker("Keep clips for", selection: Binding(
                get: { settings.keepFor },
                set: { selectKeepFor($0) }
            )) {
                ForEach(KeepFor.allCases, id: \.self) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.navigationLink)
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
                        settings.setKeepFor(KeepFor.migrated(fromMinutes: minutes))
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

            // iOS never keeps clips that apps mark as passwords or one-time codes, so this is a fact, not a switch.
            LabeledContent("Forget passwords and codes", value: "On")

            Toggle("Pause", isOn: Binding(
                get: { settings.foregroundCaptureMode == .explicitOnly },
                set: { paused in
                    settings.setForegroundCaptureMode(paused ? .explicitOnly : .automatic)
                }
            ))
            .disabled(settings.storageUnavailable)

            Button("Clear history…", role: .destructive) { showClearConfirm = true }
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
            sectionTitle("History")
        }
        .onChange(of: settings.keepFor) { _, _ in
            retentionConfirmation.cancel()
            store.enforceRetentionAndLimit()
        }
    }

    private func selectKeepFor(_ choice: KeepFor) {
        guard let applied = retentionConfirmation.select(
            choice.minutes,
            current: settings.keepFor.minutes,
            items: store.items,
            syncEnabled: settings.syncRoute != .off
        ) else { return }
        settings.setKeepFor(KeepFor.migrated(fromMinutes: applied))
    }

    // MARK: - Devices

    private var devicesSection: some View {
        Section {
            NavigationLink {
                IOSSyncSettingsPage(store: store, settings: settings, runtime: syncRuntime)
            } label: {
                LabeledContent("Your devices", value: deviceCountText)
            }

            Button {
                addDevice()
            } label: {
                chevronRow("Add device")
            }
            .foregroundStyle(.primary)
            .disabled(syncRuntime == nil)

            if serverAccountIsActive {
                Button {
                    deviceScreen = .scanToApprove
                } label: {
                    chevronRow("Scan a code")
                }
                .foregroundStyle(.primary)
            }

            if syncRuntime != nil && !serverAccountIsActive {
                Button {
                    open(.recoveryKey)
                } label: {
                    chevronRow("Use recovery key")
                }
                .foregroundStyle(.primary)
            }
        } header: {
            sectionTitle("Devices")
        }
    }

    private var deviceCountText: String {
        guard serverAccountIsActive, let server, !server.devices.isEmpty else { return "" }
        return String(server.devices.count)
    }

    private func chevronRow(_ title: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    /// A phone already on a server account shows its own code for the new device; any other phone scans one.
    private func addDevice() {
        guard serverAccountIsActive, let server else {
            open(.addDevice)
            return
        }
        showSync = true
        Task { await server.startAddingDevice() }
    }

    private func open(_ screen: DeviceScreen) {
        if settings.syncRoute == .icloud {
            screenAwaitingServerMove = screen
        } else {
            deviceScreen = screen
        }
    }

    private func finishDevices(_ message: String) {
        deviceScreen = nil
        dismiss()
        onDevicesChanged(message)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.yank(.footnote, weight: .semibold))
            .textCase(nil)
    }
}

/// How Yank saves clips from the clipboard: ask next time, check when Yank opens, or only when asked.
private struct CaptureModePage: View {
    @Bindable var settings: IOSSettings

    var body: some View {
        Form {
            Section {
                Picker("Capture from clipboard", selection: Binding(
                    get: { settings.foregroundCaptureMode },
                    set: { settings.setForegroundCaptureMode($0) }
                )) {
                    ForEach(IOSForegroundCaptureMode.settingsChoices) { mode in
                        Text(mode.choiceTitle).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .disabled(settings.storageUnavailable)
            } footer: {
                Text(settings.foregroundCaptureMode.choiceDescription)
            }
        }
        .navigationTitle("Capture from clipboard")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AboutPage: View {
    let settings: IOSSettings

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: appVersion)
                Link("GitHub", destination: URL(string: "https://github.com/koksalmehmet/yank")!)
                Link("Privacy Policy", destination: YankLinks.privacyPolicy)
                Link("Report an Issue", destination: URL(string: "https://github.com/koksalmehmet/yank/issues/new")!)
            }
        }
        .navigationTitle("About Yank")
        .navigationBarTitleDisplayMode(.inline)
    }
}
