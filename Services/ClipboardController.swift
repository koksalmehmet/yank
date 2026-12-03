// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import Carbon.HIToolbox
import CloudKit

@MainActor
struct ClipboardDependencies {
    let store: ClipboardStore
    let settings: SettingsManager
    let axPermission: AccessibilityPermission
    let appStatus: AppStatus
    let hub: HubController
    let hotkeys: HotkeyRegistry
    let openYankWindow: (YankSettingsPlace, String?) -> Void
    let recordRegisteredShortcut: (ShortcutCandidate) -> Bool
    let launcherDidPresent: (LauncherWindowController) -> Void
}

@MainActor
final class ClipboardController {
    static let cloudContainerID = "iCloud.com.thepatientzero.yank"

    private let dependencies: ClipboardDependencies
    private var clipboardWatcher: ClipboardWatcher?
    private var clipboardPanel: ClipboardPanelController?
    private var launcherWindowController: LauncherWindowController?
    private var caretLauncherWatcher: CaretLauncherWatcher?
    private let launcherHotkey = HotkeyRegistry(slot: .launcher)
    private var enrichmentService: ClipEnrichmentService?
    private var historyMemory: HistoryMemory?
    private var cloudSync: CloudKitSyncService?
    private(set) weak var launcherModel: LauncherModel?
    private var serverSync: ServerSyncController? { dependencies.appStatus.serverSync }
    private var serverRestoreTask: Task<Void, Never>?
    private var isChangingSyncRoute = false
    /// Owned here because the sync service holds it weakly, the same way it holds the store.
    private let settingsSyncBridge: SettingsSyncBridge
    /// Resolves the iCloud identity before sync starts so checkpoints cannot cross accounts.
    private let accountIdentityProvider: () async throws -> String
    private let accountStatusProvider: () async throws -> CKAccountStatus
    private var cloudSyncConfigureTask: (id: UUID, task: Task<Void, Never>)?
    private var cloudSyncStartTask: (id: UUID, task: Task<Void, Never>)?
    /// Manual sync retries setup until the service completes its first start.
    private var cloudSyncDidStart = false
    private var manualSyncRequested = false
    private let cloudSyncStartRetry = BackoffRetryScheduler(delays: ClipboardController.cloudSyncStartRetryDelays)
    /// Retry recovery pulls that fail before the network is ready.
    private let recoveryRetry = BackoffRetryScheduler(delays: ClipboardController.cloudSyncStartRetryDelays)
    private var recoveryRetryAttempt = 0
    /// A trigger arrived while setup was running; one pull runs when setup succeeds, so a push
    /// that landed after the setup pull fetched is not lost.
    private var followUpAfterSetup = false
    /// Keep recovery triggers alive across account changes so they can replace the service.
    private var recoveryTriggers: SyncRecoveryTriggers?
    private var accountChangeTask: Task<Void, Never>?
    private lazy var remoteChangeTrigger = CoalescingTrigger { [weak self] in
        _ = await self?.recoverSync()
    }
    private var observerTokens: [NSObjectProtocol] = []
    /// Remove the workspace observer from its own notification centre.
    private var wakeObserverToken: NSObjectProtocol?
    private var periodicRemotePullTask: Task<Void, Never>?
    private var pasteSequenceCoordinator: PasteSequenceCoordinator?

    private static let cloudSyncStartRetryDelays: [Duration] = [.seconds(30), .seconds(120), .seconds(600)]
    /// Periodic pulls cover best-effort silent pushes missed during sleep or throttling.
    private static let periodicRemotePullInterval: Duration = .seconds(3600)
    private static let accountIdentityDefaultsKey = "cloudkit.accountIdentity.\(cloudContainerID)"

    private var store: ClipboardStore { dependencies.store }

    init(
        dependencies: ClipboardDependencies,
        accountIdentityProvider: @escaping () async throws -> String = {
            try await CKContainer(identifier: ClipboardController.cloudContainerID).userRecordID().recordName
        },
        accountStatusProvider: @escaping () async throws -> CKAccountStatus = {
            try await CKContainer(identifier: ClipboardController.cloudContainerID).accountStatus()
        }
    ) {
        self.dependencies = dependencies
        self.settingsSyncBridge = SettingsSyncBridge(settings: dependencies.settings, store: dependencies.store)
        self.accountIdentityProvider = accountIdentityProvider
        self.accountStatusProvider = accountStatusProvider
    }

    // Use an isolated deinit to release non-Sendable observer tokens on the main actor.
    isolated deinit {
        stop()
    }

    func importSharedTool(_ text: String) {
        Task { await launcherModel?.importSharedTool(from: text) }
    }

    func start() {
        let watcher = ClipboardWatcher(store: store, settings: dependencies.settings.captureSettings)
        let pasteSequenceCoordinator = makePasteSequenceCoordinator(for: watcher)
        // Resume baselines the pasteboard change count so copies made during a saved pause are skipped.
        if dependencies.settings.capturePaused { watcher.pause() }
        if !DebugSyncSettings.usesFixture { watcher.startWatching() }
        clipboardWatcher = watcher

        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankCaptureSettingsChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let snapshot = self.dependencies.settings.captureSettings
                    self.store.captureSettings = snapshot
                    self.clipboardWatcher?.captureSettings = snapshot
                }
            }
        )

        // Off by default — clips can hold secrets; see `SettingsManager.spotlightIndexingEnabled`.
        SpotlightIndexer.setAppLockEnabled(dependencies.settings.appLockEnabled)
        if dependencies.settings.spotlightIndexingEnabled && !dependencies.settings.appLockEnabled {
            SpotlightIndexer.index(store.items)
        }
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankLocalStoreDidChange,
                                                   object: store, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self,
                          self.dependencies.settings.spotlightIndexingEnabled,
                          !self.dependencies.settings.appLockEnabled else { return }
                    SpotlightIndexer.schedule(self.store.items)
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankSpotlightIndexingChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.dependencies.settings.spotlightIndexingEnabled && !self.dependencies.settings.appLockEnabled {
                        SpotlightIndexer.index(self.store.items)
                    } else {
                        SpotlightIndexer.clear()
                    }
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankAppLockDidLock,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.pasteSequenceCoordinator?.discard()
                    self.clipboardPanel?.handleAppLockChanged(locked: true)
                    self.launcherModel?.handleAppLockChanged(locked: true)
                    self.updateTooltip()
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankSyncPreferenceChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.dependencies.settings.syncRoute != .yourServer else { return }
                    self.configureCloudSync()
                }
            }
        )

        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankSyncNowRequested,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.syncNow()
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankKeepClipsLocalRequested,
                                                   object: nil, queue: .main) { [weak self] note in
                let clipIDs = note.userInfo?[SyncNotificationKey.clipIDs] as? [UUID] ?? []
                Task { @MainActor in
                    self?.keepClipsLocalOnly(clipIDs)
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankSyncStatusChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.updateTooltip()
                }
            }
        )

        clipboardPanel = ClipboardPanelController(
            store: store, settings: dependencies.settings, permission: dependencies.axPermission,
            appStatus: dependencies.appStatus, statusAnchor: dependencies.hub.statusItemAnchorFrame,
            hub: dependencies.hub,
            openSettings: { [weak self] in self?.openYankWindow() },
            startSequence: { [weak pasteSequenceCoordinator] in pasteSequenceCoordinator?.start() },
            isSequenceActive: { [weak pasteSequenceCoordinator] in pasteSequenceCoordinator?.isActive ?? false }
        )
        let historyMemory = HistoryMemory()
        historyMemory.start(store: store, settings: dependencies.settings)
        self.historyMemory = historyMemory
        let launcher = LauncherModel(
            store: store, settings: dependencies.settings, axPermission: dependencies.axPermission, clipboardWatcher: watcher,
            openYankWindowSetting: dependencies.openYankWindow,
            onTimerChanged: { [weak hub = dependencies.hub] (timer: LauncherTimers.Running?) in hub?.showTimer(timer) },
            onKeepAwakeChanged: { [weak hub = dependencies.hub] running in hub?.showKeepAwake(running) },
            onKeepAwakeExpired: { [weak self] in self?.launcherWindowController?.keepAwakeExpired() },
            runYankCommand: { [weak self] command in
                switch command {
                case .clipboardHistory: self?.clipboardPanel?.show()
                case .settings: self?.openYankWindow()
                default: break
                }
            },
            historyMemory: historyMemory,
            showHistoryClip: { [weak self] id in
                self?.clipboardPanel?.show(tall: true, focus: id)
            }
        )
        launcher.visibleSelectedClips = { [weak self] in
            guard let panel = self?.clipboardPanel, panel.window?.isVisible == true else { return [] }
            return panel.model.selectedClips
        }
        launcherModel = launcher
        let launcherWindow = LauncherWindowController(
            store: store, model: launcher, hub: dependencies.hub, didPresent: dependencies.launcherDidPresent
        )
        launcherWindowController = launcherWindow
        launcher.presentLauncher = { [weak launcherWindow] in launcherWindow?.showWindow(nil) }
        launcher.hideForColourSample = { [weak launcherWindow] in launcherWindow?.hideForColourSample() }
        let mcp = MCPServerController(
            store: store,
            settings: dependencies.settings,
            hub: dependencies.hub,
            launcherModel: launcher,
            launcherWindow: launcherWindow,
            serverSync: { [weak self] in self?.serverSync }
        )
        dependencies.appStatus.mcpServer = mcp
        if !DebugSyncSettings.usesFixture, dependencies.settings.mcpServerEnabled {
            mcp.start()
        }
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: .yankMCPServerPreferenceChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let mcp = self.dependencies.appStatus.mcpServer else { return }
                    if self.dependencies.settings.mcpServerEnabled {
                        mcp.start()
                    } else {
                        mcp.stop()
                    }
                }
            }
        )
        if !DebugSyncSettings.usesFixture {
            caretLauncherWatcher = CaretLauncherWatcher(
                settings: dependencies.settings, permission: dependencies.axPermission, store: store,
                library: { [weak launcher] in launcher?.library ?? LauncherLibrary() },
                showClipboard: { [weak self] (caret: ClipboardCaretSession, app: NSRunningApplication) in
                    self?.clipboardPanel?.show(caret: caret, from: app)
                }
            )
        }

        configureSyncServices(launcher: launcher)

        let enrichment = ClipEnrichmentService(store: store, settings: dependencies.settings)
        enrichmentService = enrichment
        if dependencies.settings.aiTaggingEnabled { enrichment.start() }
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankAITaggingChanged,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let enrichment = self.enrichmentService else { return }
                    if self.dependencies.settings.aiTaggingEnabled { enrichment.start() } else { enrichment.stop() }
                }
            }
        )

        dependencies.hub.setPrimaryPanelProvider { [weak self] in self?.makePrimaryPanel() }
        dependencies.hub.showCapturePaused(watcher.isPaused)
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: SettingsManager.toolDidChange,
                                                   object: nil, queue: .main) { [weak self] notification in
                guard let id = notification.object as? YankTool.ID else { return }
                MainActor.assumeIsolated {
                    if id == .launcher { self?.registerLauncherHotkey() }
                    if id == .clipboard { self?.applyCapturePause() }
                }
            }
        )

        registerHotkey()
        registerLauncherHotkey()
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: .yankHotkeyChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.registerHotkey()
                    if !self.launcherHotkey.isRegistered() { self.registerLauncherHotkey() }
                    self.updateTooltip()
                }
            }
        )
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: .yankLauncherHotkeyChanged, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.registerLauncherHotkey() }
            }
        )

        updateTooltip()

        #if DEBUG
        if DebugLauncherSimulation.opensAtLaunchAndStaysOpen {
            launcherWindowController?.showWindow(nil)
            if let query = DebugLauncherSimulation.requestedQuery { launcher.query = query }
        }
        #endif
    }

    private func makePasteSequenceCoordinator(for watcher: ClipboardWatcher) -> PasteSequenceCoordinator {
        let coordinator = PasteSequenceCoordinator(
            dependencies: dependencies,
            watcher: watcher,
            onActivityChanged: { [weak self] in self?.updateTooltip() }
        )
        pasteSequenceCoordinator = coordinator
        watcher.onEligibleTextCopy = { [weak coordinator] generation, text, capturedAt in
            coordinator?.record(
                pasteboardGeneration: generation,
                text: text,
                capturedAt: capturedAt
            )
        }
        return coordinator
    }

    func stop() {
        serverRestoreTask?.cancel()
        serverSync?.stop()
        dependencies.appStatus.serverSync = nil
        dependencies.appStatus.changeSyncRoute = nil
        tearDownCloudSync()
        pasteSequenceCoordinator?.stop()
        pasteSequenceCoordinator = nil
        observerTokens.forEach { NotificationCenter.default.removeObserver($0) }
        observerTokens.removeAll()
        clipboardWatcher?.stopWatching()
        clipboardWatcher = nil
        PasteController.cancelPendingPaste()
        store.discardExpiringClips(among: Set(store.expiringClips.map(\.item.id)))
        dependencies.hotkeys.unregister()
        launcherHotkey.unregister()
        caretLauncherWatcher?.stop()
        caretLauncherWatcher = nil
        dependencies.appStatus.mcpServer?.stop()
        dependencies.appStatus.mcpServer = nil
        launcherWindowController?.close()
        launcherWindowController = nil
        dependencies.hub.setPrimaryPanelProvider(nil)
        dependencies.hub.dismissShelf()
        // Visual reset only: quitting and the update relaunch keep the saved pause.
        dependencies.hub.showCapturePaused(false)
        clipboardPanel?.close()
        clipboardPanel = nil
        enrichmentService?.stop()
        enrichmentService = nil
    }

    // MARK: - App lifecycle and sync

    /// A trigger during a pull needs a follow-up because the current pull may predate the change.
    func handleRemoteChange() {
        recoveryRetry.cancel()
        recoveryRetryAttempt = 0
        remoteChangeTrigger.trigger()
    }

    private func recoverSync() async -> Bool {
        guard dependencies.settings.syncEnabled else { return false }
        guard let cloudSync else {
            configureCloudSync()
            return false
        }
        guard cloudSyncStartTask == nil else {
            followUpAfterSetup = true
            return false
        }
        guard cloudSyncDidStart else {
            restartSetup(cloudSync)
            return false
        }
        let succeeded = await pullAndPush(cloudSync)
        if succeeded {
            recoveryRetryAttempt = 0
        } else if self.cloudSync === cloudSync {
            let attempt = recoveryRetryAttempt
            recoveryRetryAttempt += 1
            recoveryRetry.scheduleNext(afterAttempt: attempt) { [weak self] in
                self?.remoteChangeTrigger.trigger()
            }
        }
        return succeeded
    }

    private func pullAndPush(_ cloudSync: CloudKitSyncService) async -> Bool {
        guard manualSyncRequested else { return await cloudSync.handleRemoteChange() }
        manualSyncRequested = false
        let previousStatus = store.syncStatus
        let previousFailureKind = store.syncFailureKind
        store.markSyncStarted()
        let succeeded = await cloudSync.handleRemoteChange()
        // A service stopped mid-pull reports nothing; leave the status as it was before the click.
        if store.syncStatus == .syncing {
            store.restoreSyncState(previousStatus, failureKind: previousFailureKind)
        }
        return succeeded
    }

    private func restartSetup(_ cloudSync: CloudKitSyncService) {
        cloudSyncStartRetry.cancel()
        startCloudSync(cloudSync)
    }

    private func syncNow() {
        if dependencies.settings.syncRoute == .yourServer {
            serverSync?.syncNow()
            return
        }
        guard dependencies.settings.syncEnabled else { return }
        guard let cloudSync else {
            configureCloudSync()
            return
        }
        guard cloudSyncStartTask == nil else { return }
        guard cloudSyncDidStart else {
            restartSetup(cloudSync)
            return
        }
        manualSyncRequested = true
        handleRemoteChange()
    }

    private func keepClipsLocalOnly(_ clipIDs: [UUID]) {
        if dependencies.settings.syncRoute == .yourServer {
            serverSync?.keepClipsLocal(Set(clipIDs))
        } else {
            cloudSync?.keepLocalOnly(clipIDs: clipIDs)
        }
    }

    private func openYankWindow(_ destination: YankSettingsPlace = .general, setting: String? = nil) {
        dependencies.openYankWindow(destination, setting)
    }

    private func configureSyncServices(launcher: LauncherModel) {
        guard !DebugSyncSettings.usesFixture else { return }
        if let bundleIdentifier = Bundle.main.bundleIdentifier, let historyMemory {
            do {
                let directory = store.blobStore.storageDirectory.appendingPathComponent("ServerSync", isDirectory: true)
                let vault = try makeSyncSeedVault(directory: directory, bundleIdentifier: bundleIdentifier)
                let deviceKeys = try makeSyncDeviceKeyStore(directory: directory, bundleIdentifier: bundleIdentifier)
                let grants = try makeSyncGrantStore(directory: directory, bundleIdentifier: bundleIdentifier)
                let requestHeaders = try KeychainSyncRequestHeaderStore(bundleIdentifier: bundleIdentifier)
                dependencies.appStatus.serverSync = ServerSyncController(
                    store: store, settings: dependencies.settings, launcher: launcher, memory: historyMemory,
                    directory: directory, vault: vault, deviceKeys: deviceKeys, grants: grants,
                    requestHeaders: requestHeaders
                )
                launcher.pushAccount = dependencies.appStatus.serverSync
            } catch {
                store.markSyncFailed(SyncCopy.secureStorageUnavailable)
            }
        }
        dependencies.appStatus.changeSyncRoute = { [weak self] route in
            await self?.changeSyncRoute(to: route) ?? false
        }
        if dependencies.settings.syncRoute == .yourServer {
            restoreServerSync()
        } else {
            configureCloudSync()
        }
    }

    private func makeSyncSeedVault(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncSeedVault {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileVault(directory: directory) }
        #endif
        return try KeychainSyncSeedVault(bundleIdentifier: bundleIdentifier)
    }

    private func makeSyncDeviceKeyStore(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncDeviceKeyStore {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileDeviceKeyStore(directory: directory) }
        #endif
        return try KeychainSyncDeviceKeyStore(bundleIdentifier: bundleIdentifier)
    }

    private func makeSyncGrantStore(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncGrantStore {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileGrantStore(directory: directory) }
        #endif
        return try KeychainSyncGrantStore(bundleIdentifier: bundleIdentifier)
    }

    private func restoreServerSync() {
        guard let serverSync else {
            store.isRetentionHeldForSettings = false
            return
        }
        serverRestoreTask = Task { @MainActor [weak self] in
            await serverSync.restore()
            guard !Task.isCancelled, self?.dependencies.settings.syncRoute == .yourServer else { return }
            if serverSync.recoveryKey != nil || serverSync.keyChange != nil {
                self?.openYankWindow(.sync)
            }
            self?.serverRestoreTask = nil
        }
    }

    private func changeSyncRoute(to route: SyncRoute) async -> Bool {
        let previous = dependencies.settings.syncRoute
        guard route != previous else { return true }
        guard !isChangingSyncRoute else { return false }
        isChangingSyncRoute = true
        defer { isChangingSyncRoute = false }
        if previous == .yourServer {
            await serverRestoreTask?.value
            guard let serverSync, await serverSync.leave() else { return false }
        }
        if route == .yourServer {
            guard serverSync != nil else { return false }
            tearDownCloudSync()
            store.prepareForServerSync()
        }
        dependencies.settings.setSyncRoute(route)
        switch route {
        case .yourServer:
            restoreServerSync()
        case .off where previous == .yourServer:
            store.markServerSyncOff()
        case .off, .icloud:
            configureCloudSync()
        }
        return true
    }

    func installSetupShortcuts(launcher: ShortcutCandidate, clipboard: ShortcutCandidate) -> Bool {
        let spotlight = SpotlightShortcut.current()
        guard launcher != clipboard, launcher != spotlight, clipboard != spotlight else { return false }
        dependencies.hotkeys.unregister()
        launcherHotkey.unregister()
        guard bindClipboardShortcut(clipboard), bindLauncherShortcut(launcher) else {
            registerHotkey()
            registerLauncherHotkey()
            return false
        }
        dependencies.appStatus.hotkeyRegistrationFailed = false
        dependencies.appStatus.launcherHotkeyRegistrationFailed = false
        updateHubShortcutAttention()
        return true
    }

    private func registerHotkey() {
        defer { updateHubShortcutAttention() }
        let settings = dependencies.settings
        let shortcut = settings.clipboardShortcut
        if settings.launcherShortcut == shortcut {
            launcherHotkey.unregister()
        }
        let registered = bindClipboardShortcut(shortcut)
        dependencies.appStatus.hotkeyRegistrationFailed = !registered
        if !registered {
            Log.hotkey.warning("Global hotkey registration failed — conflicting app or permission denied.")
            pasteSequenceCoordinator?.hotkeyRegistrationDidFail()
        }
    }

    private func bindClipboardShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        if shortcut == SpotlightShortcut.current() {
            dependencies.hotkeys.unregister()
            return false
        }
        return dependencies.hotkeys.register(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
            guard let self, !recordRegisteredShortcut(shortcut) else { return }
            handleGlobalShortcut()
        }
    }

    private func registerLauncherHotkey() {
        defer { updateHubShortcutAttention() }
        let settings = dependencies.settings
        guard settings.isToolEnabled(.launcher), let shortcut = settings.launcherShortcut else {
            launcherHotkey.unregister()
            dependencies.appStatus.launcherHotkeyRegistrationFailed = false
            return
        }
        guard shortcut != settings.clipboardShortcut else {
            launcherHotkey.unregister()
            dependencies.appStatus.launcherHotkeyRegistrationFailed = true
            return
        }
        dependencies.appStatus.launcherHotkeyRegistrationFailed = !bindLauncherShortcut(shortcut)
    }

    private func bindLauncherShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        if shortcut == SpotlightShortcut.current() {
            launcherHotkey.unregister()
            return false
        }
        return launcherHotkey.register(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] time in
            guard let self, !recordRegisteredShortcut(shortcut) else { return }
            launcherWindowController?.handleGlobalShortcut(at: time)
        }
    }

    private func recordRegisteredShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        launcherWindowController?.recordRegisteredShortcut(shortcut) == true
            || dependencies.recordRegisteredShortcut(shortcut)
    }

    private func configureCloudSync() {
        guard !DebugSyncSettings.usesFixture, dependencies.settings.syncRoute != .yourServer else { return }
        guard dependencies.settings.syncEnabled else {
            tearDownCloudSync(reason: .disabled)
            return
        }
        guard CloudContainerProvisioning.isProvisioned(for: Self.cloudContainerID) else {
            Log.app.info("CloudKit container not provisioned; running local-only.")
            tearDownCloudSync(reason: .notProvisioned)
            return
        }
        startRecoveryTriggers()
        guard cloudSync == nil, cloudSyncConfigureTask == nil else { return }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let didReset = await CloudKitAccountChangeGuard.resetIfAccountChanged(
                containerIdentifier: Self.cloudContainerID,
                defaultsKey: Self.accountIdentityDefaultsKey,
                defaults: .standard,
                resolveIdentity: self.accountIdentityProvider,
                resetPersistedState: CloudKitSyncService.resetPersistedState(containerIdentifier:defaults:)
            )
            if didReset {
                Log.app.info("iCloud account changed; reset CloudKit sync checkpoints.")
            }
            guard !Task.isCancelled, self.cloudSyncConfigureTask?.id == taskID else { return }
            self.cloudSyncConfigureTask = nil
            guard self.cloudSync == nil else { return }
            let sync = CloudKitSyncService(
                containerIdentifier: Self.cloudContainerID,
                store: self.store,
                settingsStore: self.settingsSyncBridge,
                launcherStore: self.launcherModel,
                memoryStore: self.historyMemory
            )
            sync.enableEncryptionRollout(deviceID: DeviceIdentity.current, statusReporter: self.store)
            self.cloudSync = sync
            self.cloudSyncDidStart = false
            self.startCloudSync(sync)
            self.startCatchUpTriggers()
        }
        cloudSyncConfigureTask = (taskID, task)
    }

    private func startCloudSync(_ sync: CloudKitSyncService, retryAttempt: Int = 0) {
        // Every setup attempt asks the system for pushes again; registering is idempotent.
        NSApp.registerForRemoteNotifications()
        let taskID = UUID()
        let task = Task { @MainActor [weak self, weak sync] in
            guard let sync else { return }
            // Hold age retention until sync reads the current settings.
            self?.store.isRetentionHeldForSettings = true
            let result = await sync.start()
            guard let self,
                  !Task.isCancelled,
                  self.cloudSyncStartTask?.id == taskID,
                  self.cloudSync === sync else { return }
            self.cloudSyncStartTask = nil
            if case .started = result {
                self.cloudSyncDidStart = true
                if self.followUpAfterSetup {
                    self.followUpAfterSetup = false
                    self.remoteChangeTrigger.trigger()
                }
            }
            if case .failed(let message) = result {
                Log.app.error("CloudKit sync failed to start: \(message, privacy: .public)")
                self.cloudSyncStartRetry.scheduleNext(afterAttempt: retryAttempt) { [weak self, weak sync] in
                    // A retry is a no-op once the service is torn down or replaced.
                    guard let self, let sync, self.cloudSync === sync else { return }
                    self.startCloudSync(sync, retryAttempt: retryAttempt + 1)
                }
            }
        }
        cloudSyncStartTask = (taskID, task)
    }

    /// Wake and periodic pulls cover best-effort silent pushes missed during sleep.
    private func startCatchUpTriggers() {
        guard wakeObserverToken == nil else { return }
        wakeObserverToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleRemoteChange() }
        }
        periodicRemotePullTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.periodicRemotePullInterval)
                guard !Task.isCancelled, let self else { return }
                self.handleRemoteChange()
            }
        }
    }

    private func stopCatchUpTriggers() {
        if let wakeObserverToken {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserverToken)
            self.wakeObserverToken = nil
        }
        periodicRemotePullTask?.cancel()
        periodicRemotePullTask = nil
    }

    private func startRecoveryTriggers() {
        guard recoveryTriggers == nil else { return }
        let triggers = SyncRecoveryTriggers(
            container: CKContainer(identifier: Self.cloudContainerID),
            onNetworkRestored: { [weak self] in self?.handleRemoteChange() },
            onAccountChanged: { [weak self] in self?.accountDidChange() }
        )
        triggers.start()
        recoveryTriggers = triggers
    }

    /// Account notifications can fire without a switch. Replace the service only for a missing or different account.
    private func accountDidChange() {
        guard dependencies.settings.syncEnabled else { return }
        accountChangeTask?.cancel()
        accountChangeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let status = await self.probeAccountStatus()
            let identity = await self.probeAccountIdentity()
            guard !Task.isCancelled else { return }
            let accountGone = status == .noAccount || status == .restricted
            if let identity, !accountGone {
                let persisted = UserDefaults.standard.string(forKey: Self.accountIdentityDefaultsKey)
                if self.cloudSync != nil, persisted == nil || persisted == identity {
                    UserDefaults.standard.set(identity, forKey: Self.accountIdentityDefaultsKey)
                    // Signing back in to the same account: a service whose setup failed while
                    // the account was gone repeats it.
                    if !self.cloudSyncDidStart { self.handleRemoteChange() }
                    return
                }
            } else if !accountGone {
                return
            }
            Log.app.info("iCloud account changed; replacing the sync service.")
            self.tearDownCloudSync(stopRecoveryTriggers: false)
            self.configureCloudSync()
        }
    }

    private func probeAccountStatus() async -> CKAccountStatus? {
        do {
            return try await accountStatusProvider()
        } catch {
            Log.app.info("Could not check the iCloud account status: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func probeAccountIdentity() async -> String? {
        do {
            return try await accountIdentityProvider()
        } catch {
            Log.app.info("Could not read the iCloud account identity: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// `stopRecoveryTriggers: false` is for replacing the service after an account change: the
    /// network and account triggers keep running through the rebuild.
    private func tearDownCloudSync(reason: SyncStatus.Reason? = nil, stopRecoveryTriggers: Bool = true) {
        cloudSync?.stop()
        cloudSyncConfigureTask?.task.cancel()
        cloudSyncConfigureTask = nil
        cloudSyncStartTask?.task.cancel()
        cloudSyncStartTask = nil
        cloudSyncStartRetry.cancel()
        recoveryRetry.cancel()
        recoveryRetryAttempt = 0
        followUpAfterSetup = false
        remoteChangeTrigger.cancel()
        manualSyncRequested = false
        stopCatchUpTriggers()
        if stopRecoveryTriggers {
            accountChangeTask?.cancel()
            accountChangeTask = nil
            recoveryTriggers?.stop()
            recoveryTriggers = nil
        }
        cloudSync = nil
        cloudSyncDidStart = false
        NSApp.unregisterForRemoteNotifications()
        if let reason {
            store.markSyncUnavailable(reason: reason)
        } else {
            store.clearSyncProgress()
        }
    }

    private func handleGlobalShortcut() {
        AppLockController.shared.checkIdleExpiry()
        if AppLockController.shared.isLocked {
            pasteSequenceCoordinator?.discard()
            clipboardPanel?.clipboardShortcut(canCycle: false)
            return
        }
        if pasteSequenceCoordinator?.handleShortcut() == true { return }
        let settings = dependencies.settings
        let chord = settings.hotkeyKeyCode == UInt16(kVK_ANSI_V)
            && settings.hotkeyModifiers == HotkeyModifiers(shift: true, command: true)
        let held = NSEvent.modifierFlags.isSuperset(of: [.command, .shift])
        clipboardPanel?.clipboardShortcut(canCycle: chord && held)
    }

    func showHistoryWindow(focusing clipID: UUID? = nil) {
        clipboardPanel?.show(tall: true, focus: clipID)
    }

    private func updateTooltip() {
        let settings = dependencies.settings
        let shortcut = settings.clipboardShortcut.displayString
        let isSequenceActive = pasteSequenceCoordinator?.isActive == true
        dependencies.hub.setTooltip(
            headline: isSequenceActive ? "Paste next — \(shortcut)" : "Yank",
            syncProblem: syncSummary.problemLine,
            hint: isSequenceActive ? "Click for paste sequence controls" : "Click to open the Yank menu"
        )
    }

    // MARK: - Hub command panel

    private var syncSummary: HubSyncSummary {
        HubSyncSummary(
            status: store.syncStatus,
            failureKind: store.syncFailureKind,
            waitingCount: store.visibleWaitingClips.count,
            clipsReceived: store.syncClipsReceived
        )
    }

    private func makePrimaryPanel() -> HubPrimaryPanel {
        let settings = dependencies.settings
        let openLauncher: @MainActor (NSRunningApplication?) -> Void = { [weak self] (app: NSRunningApplication?) in
            self?.launcherWindowController?.showWindow(nil, targeting: app)
        }
        let status = dependencies.appStatus
        let shortcut = status.hotkeyRegistrationFailed ? LauncherSetting.shortcut : .launcher
        let fixShortcut: @MainActor () -> Void = { [weak self] in
            self?.openYankWindow(.general, setting: shortcut.rawValue)
        }
        let allowSleep: @MainActor () -> Void = { [weak self] in self?.launcherWindowController?.allowSleepFromMenu() }
        AppLockController.shared.checkIdleExpiry()
        let isLocked = AppLockController.shared.isLocked
        return HubPrimaryPanel(
            isPaused: clipboardWatcher?.isPaused ?? false,
            ignoreNextCopyArmed: clipboardWatcher?.ignoreNextChange ?? false,
            isPasteSequenceActive: !isLocked && (pasteSequenceCoordinator?.isActive ?? false),
            canRepeatPasteSequence: !isLocked && (pasteSequenceCoordinator?.canRepeatPrevious ?? false),
            sync: syncSummary,
            launcherShortcut: settings.launcherShortcut,
            clipboardShortcut: settings.clipboardShortcut,
            onOpenHistory: { [weak self] (app: NSRunningApplication?) in
                self?.clipboardPanel?.show(tall: true, statusItem: true, from: app)
            },
            onOpenLauncher: settings.isToolEnabled(.launcher) ? openLauncher : nil,
            onTogglePasteSequence: { [weak self] in
                AppLockController.shared.checkIdleExpiry()
                guard !AppLockController.shared.isLocked else {
                    self?.pasteSequenceCoordinator?.discard()
                    self?.clipboardPanel?.show(tall: false, statusItem: true)
                    return
                }
                self?.pasteSequenceCoordinator?.toggle()
            },
            onRepeatPasteSequence: { [weak self] (previousApp: NSRunningApplication?) in
                AppLockController.shared.checkIdleExpiry()
                guard !AppLockController.shared.isLocked else {
                    self?.pasteSequenceCoordinator?.discard()
                    self?.clipboardPanel?.show(tall: false, statusItem: true, from: previousApp)
                    return
                }
                self?.pasteSequenceCoordinator?.repeatPrevious(previousApp: previousApp)
            },
            onTogglePause: { [weak self] in
                guard let self else { return }
                dependencies.settings.setCapturePaused(!dependencies.settings.capturePaused)
            },
            onIgnoreNextCopy: { [weak self] in self?.clipboardWatcher?.ignoreNextCopy() },
            onFixShortcut: status.hotkeyRegistrationFailed || status.launcherHotkeyRegistrationFailed ? fixShortcut : nil,
            onSettings: { [weak self] in self?.openYankWindow() },
            onSyncNow: { [weak self] in self?.syncNow() },
            onSyncOpenSettings: { [weak self] in self?.openYankWindow(.sync) },
            onAllowSleep: launcherModel?.isKeepingAwake == true ? allowSleep : nil
        )
    }

    private func updateHubShortcutAttention() {
        let status = dependencies.appStatus
        dependencies.hub.showShortcutProblem(status.hotkeyRegistrationFailed || status.launcherHotkeyRegistrationFailed)
    }

    private func applyCapturePause() {
        let paused = dependencies.settings.capturePaused
        if let watcher = clipboardWatcher {
            if paused {
                if pasteSequenceCoordinator?.isActive == true { pasteSequenceCoordinator?.cancel() }
                watcher.pause()
            } else {
                watcher.resume()
            }
        }
        dependencies.hub.showCapturePaused(paused)
    }

    func clearHistory(attachedTo window: NSWindow) {
        let alert = NSAlert()
        let syncEnabled = dependencies.settings.syncEnabled
        let serverSync = dependencies.appStatus.hasServerSyncAccount
        alert.messageText = SyncCopy.clearHistoryTitle(syncEnabled: syncEnabled, serverSync: serverSync)
        alert.informativeText = [
            SyncCopy.clearHistoryMessage(syncEnabled: syncEnabled, serverSync: serverSync),
            HeldClipsNotice.clearWarning(count: store.heldClipCount)
        ].compactMap { $0 }.joined(separator: " ")
        alert.alertStyle = .warning
        // Add Cancel first so Return and Escape dismiss the confirmation.
        alert.addButton(withTitle: "Cancel")
        let clearButton = alert.addButton(withTitle: "Clear")
        clearButton.hasDestructiveAction = true

        alert.beginSheetModal(for: window) { [weak self] (response: NSApplication.ModalResponse) in
            if response == .alertSecondButtonReturn { self?.confirmClearHistory() }
        }
    }

    private func confirmClearHistory() {
        pasteSequenceCoordinator?.discard()
        if dependencies.settings.syncEnabled {
            CloudKitSyncService.requestHistoryClear(containerIdentifier: Self.cloudContainerID)
        }
        store.clear()
    }
}

enum CloudKitAccountChangeGuard {
    /// Reset the container's checkpoints only when both the persisted and current identities are known and differ.
    @discardableResult
    @MainActor
    static func resetIfAccountChanged(
        containerIdentifier: String,
        defaultsKey: String,
        defaults: UserDefaults,
        resolveIdentity: () async throws -> String,
        resetPersistedState: (String, UserDefaults) -> Void
    ) async -> Bool {
        let currentIdentity: String
        do {
            currentIdentity = try await resolveIdentity()
        } catch {
            return false
        }
        let previousIdentity = defaults.string(forKey: defaultsKey)
        var didReset = false
        if let previousIdentity, previousIdentity != currentIdentity {
            resetPersistedState(containerIdentifier, defaults)
            didReset = true
        }
        defaults.set(currentIdentity, forKey: defaultsKey)
        return didReset
    }
}

/// Retain at most one follow-up when triggers arrive during an active run.
@MainActor
final class CoalescingTrigger {
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var pending = false
    private let operation: () async -> Void

    init(operation: @escaping () async -> Void) {
        self.operation = operation
    }

    func trigger() {
        guard active == nil else {
            pending = true
            return
        }
        run()
    }

    private func run() {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            await self?.operation()
            guard let self, !Task.isCancelled, self.active?.id == taskID else { return }
            self.active = nil
            if self.pending {
                self.pending = false
                self.run()
            }
        }
        active = (taskID, task)
    }

    func cancel() {
        active?.task.cancel()
        active = nil
        pending = false
    }
}

@MainActor
final class BackoffRetryScheduler {
    private let delays: [Duration]
    private var pendingRetry: Task<Void, Never>?

    init(delays: [Duration]) {
        self.delays = delays
    }

    func scheduleNext(afterAttempt attempt: Int, action: @escaping () -> Void) {
        guard attempt < delays.count else { return }
        pendingRetry?.cancel()
        let delay = delays[attempt]
        pendingRetry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.pendingRetry = nil
            action()
        }
    }

    func cancel() {
        pendingRetry?.cancel()
        pendingRetry = nil
    }
}
