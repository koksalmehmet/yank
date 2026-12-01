// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import Observation
import Darwin

@MainActor
@Observable
final class AppStatus {
    var hotkeyRegistrationFailed = false
    var launcherHotkeyRegistrationFailed = false
    var serverSync: ServerSyncController?
    var mcpServer: MCPServerController?
    var hasServerSyncAccount: Bool {
        switch serverSync?.accountStatus {
        case .active, .changingKey: true
        default: false
        }
    }
    @ObservationIgnored var changeSyncRoute: ((SyncRoute) async -> Bool)?
}

struct CloudKitBackfillCommandOutcome: Equatable {
    let marker: String
    let exitStatus: Int32

    static func prerequisiteFailure(_ reason: String) -> Self {
        failure(reason: reason)
    }

    static func completed(dryRun: Bool, result: CloudKitBackfillResult) -> Self {
        let fields =
            "dryRun=\(dryRun) "
            + "local=\(result.localRecordCount) "
            + "presentBefore=\(result.presentRecordCountBefore) "
            + "missingBefore=\(result.missingRecordCountBefore) "
            + "uploaded=\(result.uploadedRecordCount) "
            + "presentAfter=\(result.presentRecordCountAfter) "
            + "remainingMissing=\(result.remainingMissingRecordCount)"
        if dryRun || result.converged {
            return Self(
                marker: "YANK_CLOUD_BACKFILL_RESULT status=success \(fields)",
                exitStatus: EXIT_SUCCESS
            )
        }
        return Self(
            marker: "YANK_CLOUD_BACKFILL_RESULT status=failure \(fields)",
            exitStatus: EXIT_FAILURE
        )
    }

    static func failed(_ error: any Error) -> Self {
        failure(reason: error.localizedDescription)
    }

    private static func failure(reason: String) -> Self {
        let normalized = reason
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: "-")
            .prefix(240)
        return Self(
            marker: "YANK_CLOUD_BACKFILL_FAILURE reason=\(normalized)",
            exitStatus: EXIT_FAILURE
        )
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let backfillArgument = "--cloudkit-backfill"
    private static let backfillDryRunArgument = "--cloudkit-backfill-dry-run"

    let settings = SettingsManager.shared
    let permissions = YankPermissions.shared
    var axPermission: AccessibilityPermission { permissions.accessibility }
    let appStatus = AppStatus()
    let clipboardStore = ClipboardStore(
        settings: SettingsManager.shared.captureSettings,
        deferHistoryLoad: true,
        rememberClipSources: SettingsManager.shared.rememberClipSources
    )

    private var clipboardController: ClipboardController?
    private var hub: HubController?
    private var yankWindowController: YankWindowController?
    private var pendingYankReopen = false
    private var pendingToolImport: String?
    private var pendingLibraryInvite: String?
    #if DEBUG
    private var noteFixture: FloatingNoteController?
    #endif
    /// Spotlight requests received during a cold launch wait for the clipboard controller.
    private var pendingSpotlightClipID: UUID?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !DebugSyncSettings.usesFixture, startCloudKitBackfillCommandIfRequested() {
            return
        }

        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-YankDebugNoteFixture") {
            let note = FloatingNoteController(text: "Send the draft\nPick up the keys\nBook the train")
            noteFixture = note
            note.showWindow(nil)
            return
        }
        #endif

        // Restore staged update state before the hub registers its observers.
        if !DebugSyncSettings.usesFixture {
            settings.prepareYankWindowUpgrade()
            clipboardStore.captureSettings = settings.captureSettings
            clipboardStore.setRememberClipSources(settings.rememberClipSources)
            UpdateService.shared.checkIfJustUpdated()
        }

        settings.applyLauncherAppearance()
        AppLockController.shared.configure(enabled: settings.appLockEnabled, timeout: settings.appLockTimeout)
        let hub = HubController(footer: HubAppFooter(
            updateMenu: { UpdateService.shared.menuPresentation },
            updateAttention: { UpdateService.shared.state.attentionText },
            onUpdateAction: { UpdateService.shared.handleMenuAction($0) },
            onQuit: { NSApplication.shared.terminate(nil) }
        ), settings: settings)
        self.hub = hub

        // Load history before enabling capture or sync. When sync is available, wait for its settings before applying age retention.
        clipboardStore.isRetentionHeldForSettings = !DebugSyncSettings.usesFixture
            && (settings.syncRoute == .yourServer
                || (settings.syncEnabled && CloudContainerProvisioning.isProvisioned(
                    for: ClipboardController.cloudContainerID)))
        Task { @MainActor [weak self] in
            guard let self else { return }
            await clipboardStore.hydrate()
            let clipboard = ClipboardController(
                dependencies: ClipboardDependencies(
                    store: clipboardStore,
                    settings: settings,
                    axPermission: axPermission,
                    appStatus: appStatus,
                    hub: hub,
                    hotkeys: HotkeyRegistry(),
                    openYankWindow: { [weak self] (place: YankSettingsPlace, setting: String?) in
                        self?.openYankWindow(place, setting: setting)
                    },
                    recordRegisteredShortcut: { [weak self] (candidate: ShortcutCandidate) in
                        self?.yankWindowController?.recordRegisteredShortcut(candidate) ?? false
                    },
                    launcherDidPresent: { [weak self] (launcher: LauncherWindowController) in
                        self?.yankWindowController?.launcherDidPresent(launcher)
                    }
                )
            )
            clipboardController = clipboard
            clipboard.start()
            if let pendingToolImport {
                clipboard.importSharedTool(pendingToolImport)
                self.pendingToolImport = nil
            }
            if let pendingLibraryInvite {
                openLibraryInvite(pendingLibraryInvite)
                self.pendingLibraryInvite = nil
            }
            #if DEBUG
            if let link = Self.argument(after: "-YankDebugImportTool") {
                clipboard.importSharedTool(link)
            }
            #endif
            defer {
                pendingYankReopen = false
                pendingSpotlightClipID = nil
            }
            #if DEBUG
            if let place = DebugYankWindow.place {
                openYankWindow(place, setting: DebugYankWindow.setting, previewFirstRun: DebugYankWindow.firstRun)
                return
            }
            if DebugLauncherSimulation.opensAtLaunchAndStaysOpen { return }
            #endif
            if let clipID = pendingSpotlightClipID {
                clipboard.showHistoryWindow(focusing: clipID)
            }
            if pendingYankReopen || (settings.pendingYankSetup != nil && pendingSpotlightClipID == nil) {
                openYankWindow()
            }
        }

        guard !DebugSyncSettings.usesFixture else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            UpdateService.shared.checkOnLaunchIfNeeded()
        }
        UpdateService.shared.startPeriodicChecks()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        permissions.applicationDidBecomeActive()
    }

    func applicationWillTerminate(_ notification: Notification) {
        SyncRecoveryKeyPasteboard.clearIfCurrent()
        Self.terminate(store: clipboardStore, controller: clipboardController)
    }

    /// Commit pending deletes before tearing down sync so the tombstones can be pushed.
    static func terminate(store: ClipboardStore, controller: ClipboardController?) {
        store.commitPendingDeleteIfNeeded()
        if let controller { controller.stop() }
        else { store.discardExpiringClips(among: Set(store.expiringClips.map(\.item.id))) }
        store.flushPendingWrites()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        if SyncAccountCoordinator.isSharedLibraryInviteURL(url) {
            if clipboardController != nil {
                openLibraryInvite(url.absoluteString)
            } else {
                pendingLibraryInvite = url.absoluteString
            }
            return
        }
        if let clipboardController {
            clipboardController.importSharedTool(url.absoluteString)
        } else {
            pendingToolImport = url.absoluteString
        }
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        clipboardController?.handleRemoteChange()
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard let clipID = SpotlightActivity.clipID(from: userActivity) else { return false }
        if let clipboardController {
            clipboardController.showHistoryWindow(focusing: clipID)
        } else {
            pendingSpotlightClipID = clipID
        }
        return true
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Log.app.error("Could not register for remote notifications: \(error.localizedDescription, privacy: .public)")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if clipboardController == nil {
            pendingYankReopen = true
        } else {
            openYankWindow()
        }
        return false
    }

    #if DEBUG
    private static func argument(after flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        let value = arguments[index + 1]
        return value.hasPrefix("-") ? nil : value
    }
    #endif

    @objc private func openSettingsFromMenu() {
        openYankWindow()
    }

    @objc private func openAboutFromMenu() {
        openYankWindow(.about)
    }

    private func installMainMenu() {
        let main = NSMenu()
        let app = NSMenu(title: "Yank")
        let edit = NSMenu(title: "Edit")
        for menu in [app, edit] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            main.addItem(item)
            item.submenu = menu
        }

        app.addItem(withTitle: "About Yank", action: #selector(openAboutFromMenu), keyEquivalent: "").target = self
        app.addItem(withTitle: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Yank", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Yank", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
    }

    private func openLibraryInvite(_ link: String) {
        openYankWindow(.sync)
        yankWindowController?.openJoinLibrary(link: link)
    }

    private func openYankWindow(_ place: YankSettingsPlace = .general, setting: String? = nil,
                                previewFirstRun: Bool = false) {
        if let yankWindowController {
            yankWindowController.open(place, setting: setting, previewFirstRun: previewFirstRun)
            return
        }
        guard let clipboardController, let launcher = clipboardController.launcherModel else {
            pendingYankReopen = true
            return
        }
        let model = YankWindowModel(
            settings: settings, store: clipboardStore, status: appStatus, permissions: permissions, launcher: launcher,
            clearHistory: { [weak self, weak clipboardController] in
                guard let window = self?.yankWindowController?.window else { return }
                clipboardController?.clearHistory(attachedTo: window)
            },
            installShortcuts: { [weak clipboardController] (launcher: ShortcutCandidate, clipboard: ShortcutCandidate) in
                clipboardController?.installSetupShortcuts(launcher: launcher, clipboard: clipboard) ?? false
            }
        )
        let controller = YankWindowController(model: model) { [weak self] in
            self?.hub?.showFirstRunMenuHint()
        }
        yankWindowController = controller
        controller.open(place, setting: setting, previewFirstRun: previewFirstRun)
    }

    // MARK: - One-time CloudKit recovery

    private func startCloudKitBackfillCommandIfRequested() -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        let dryRun = arguments.contains(Self.backfillDryRunArgument)
        guard dryRun || arguments.contains(Self.backfillArgument) else { return false }

        NSApp.setActivationPolicy(.prohibited)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await clipboardStore.hydrate()
            guard settings.syncEnabled else {
                finishBackfillCommand(.prerequisiteFailure("sync-disabled"))
            }
            guard CloudContainerProvisioning.isProvisioned(for: ClipboardController.cloudContainerID) else {
                finishBackfillCommand(.prerequisiteFailure("container-not-provisioned"))
            }

            do {
                let sync = CloudKitSyncService(
                    containerIdentifier: ClipboardController.cloudContainerID,
                    store: clipboardStore
                )
                sync.enableEncryptionRollout(deviceID: DeviceIdentity.current, statusReporter: nil)
                let result = try await sync.backfillMissingLocalRecords(dryRun: dryRun)
                finishBackfillCommand(.completed(dryRun: dryRun, result: result))
            } catch {
                finishBackfillCommand(.failed(error))
            }
        }
        return true
    }

    private func finishBackfillCommand(_ outcome: CloudKitBackfillCommandOutcome) -> Never {
        Self.writeBackfillOutput(outcome.marker)
        clipboardStore.flushPendingWrites()
        exit(outcome.exitStatus)
    }

    private static func writeBackfillOutput(_ output: String) {
        guard let data = "\(output)\n".data(using: .utf8) else { return }
        FileHandle.standardOutput.write(data)
        try? FileHandle.standardOutput.synchronize()
    }

}
