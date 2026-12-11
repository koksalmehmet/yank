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
        case recoveryKey

        var id: String { rawValue }
    }

    @State private var showSync = false
    @State private var deviceScreen: DeviceScreen?
    @State private var screenAwaitingServerMove: DeviceScreen?

    @Environment(\.dismiss) private var dismiss

    private var server: ServerSyncController? { syncRuntime?.serverSync }

    var body: some View {
        NavigationStack {
            Form {
                NavigationLink("General") { IOSGeneralSettingsPage(settings: settings) }
                NavigationLink("History") { IOSHistorySettingsPage(store: store, settings: settings) }
                NavigationLink("Devices") {
                    IOSDevicesSettingsPage(
                        store: store, settings: settings, runtime: syncRuntime,
                        addDevice: addDevice, useRecoveryKey: { open(.recoveryKey) }
                    )
                }
                NavigationLink("Commands") { IOSCommandsSettingsPage(settings: settings, runtime: syncRuntime) }
            }
            .scrollContentBackground(.hidden)
            .background(Color.yankSurface)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showSync) {
                IOSSyncSettingsPage(store: store, settings: settings, runtime: syncRuntime, addDevice: addDevice)
            }
            .onChange(of: syncSettingsRequest, initial: true) { _, request in
                if request != 0 { showSync = true }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .font(.yank(.body))
        .foregroundStyle(Color.yankText)
        .toggleStyle(YankToggleStyle())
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
        .interactiveDismissDisabled(syncRuntime?.serverSync?.recoveryKey != nil)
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

    /// A phone already on a server account shows its own code for the new device; any other phone scans one.
    private func addDevice() {
        guard syncRuntime?.hasActiveServerAccount == true, let server else {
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
}

private extension IOSAppRuntime {
    var hasActiveServerAccount: Bool {
        guard let serverSync else { return false }
        if case .active = serverSync.accountStatus { return true }
        return false
    }
}

private extension View {
    /// The page title of a Settings page.
    func settingsPageTitle(_ title: String) -> some View {
        scrollContentBackground(.hidden)
            .background(Color.yankSurface)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - General

private struct IOSGeneralSettingsPage: View {
    @Bindable var settings: IOSSettings
    @State private var showLockUnavailable = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var keyboardIsOn: Bool {
        AppGroupContainer.keyboardSeen || settings.confirmedCaptureMethods.contains(.keyboard)
    }

    var body: some View {
        Form {
            Section {
                Button {
                    AppSettingsLink.openAppSettings()
                } label: {
                    LabeledContent("Yank keyboard") {
                        HStack(spacing: Space.sm) {
                            Text(keyboardIsOn ? "On" : "Off")
                            Image(systemName: "chevron.right")
                                .font(.yank(.footnote, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .foregroundStyle(.primary)

                Toggle(lockTitle, isOn: lockBinding)
                    .disabled(settings.storageUnavailable)
            }

            Section {
                NavigationLink("About Yank") { AboutPage(settings: settings) }
            }

            Section {
                NavigationLink("Voice") { IOSSpeechSettingsPage(settings: settings) }
            }
        }
        .settingsPageTitle("General")
        .animation(IOSMotion.state(reduceMotion), value: settings.appLockEnabled)
        .alert("Lock Yank", isPresented: $showLockUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Set a passcode in Settings to unlock Yank.")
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
}

// MARK: - History

private struct IOSHistorySettingsPage: View {
    var store: ClipStore
    @Bindable var settings: IOSSettings
    @State private var showClearConfirm = false
    @State private var retentionConfirmation = RetentionConfirmation()

    private var usesServerSync: Bool { settings.syncRoute == .yourServer }

    var body: some View {
        Form {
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
                    Button("Delete clips", role: .destructive) {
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

                // iOS never keeps clips that apps mark as passwords or one-time codes, so the switch is on and fixed.
                Toggle("Forget passwords and codes", isOn: .constant(true))
                    .disabled(true)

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
                        Button("Clear history", role: .destructive) {
                            IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                            store.clear()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text([
                            usesServerSync
                                ? "This permanently deletes every clip on \(IOSDeviceWords.onThisDevice). Clips \(IOSDeviceWords.onThisDevice) knows about will also be deleted from other devices as they sync. Saved items stay."
                                : SyncCopy.clearHistoryMessage(syncEnabled: settings.syncEnabled),
                            HeldClipsNotice.clearWarning(count: store.heldClipCount)
                        ].compactMap { $0 }.joined(separator: " "))
                    }
            }
        }
        .settingsPageTitle("History")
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
}

// MARK: - Devices

private struct IOSDevicesSettingsPage: View {
    var store: ClipStore
    let settings: IOSSettings
    let runtime: IOSAppRuntime?
    let addDevice: () -> Void
    let useRecoveryKey: () -> Void

    private var deviceCountText: String {
        guard let server = runtime?.serverSync, runtime?.hasActiveServerAccount == true, !server.devices.isEmpty else {
            return ""
        }
        return String(server.devices.count)
    }

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    IOSSyncSettingsPage(store: store, settings: settings, runtime: runtime, addDevice: addDevice)
                } label: {
                    LabeledContent("Your devices", value: deviceCountText)
                }

                Button(action: addDevice) {
                    chevronRow("Add device")
                }
                .foregroundStyle(.primary)
                .disabled(runtime == nil)

                if runtime != nil && runtime?.hasActiveServerAccount != true {
                    Button(action: useRecoveryKey) {
                        chevronRow("Use recovery key")
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
        .settingsPageTitle("Devices")
    }

    private func chevronRow(_ title: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.yank(.footnote, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Commands

private struct IOSCommandsSettingsPage: View {
    @Bindable var settings: IOSSettings
    let runtime: IOSAppRuntime?

    var body: some View {
        Form {
            IOSDigestSettings(settings: settings, runtime: runtime)
        }
        .settingsPageTitle("Commands")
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
                Link("Privacy policy", destination: YankLinks.privacyPolicy)
                Link("Report an issue", destination: URL(string: "https://github.com/koksalmehmet/yank/issues/new")!)
            }
        }
        .navigationTitle("About Yank")
        .navigationBarTitleDisplayMode(.inline)
    }
}
