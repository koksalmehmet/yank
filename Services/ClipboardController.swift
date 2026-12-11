// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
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
}

@MainActor
final class ClipboardController {
    static let cloudContainerID = "iCloud.com.thepatientzero.yank"
    /// Where the speech models live: large downloads that are not backed up.
    private static var speechDirectory: URL { yankSupportDirectory.appendingPathComponent("Speech", isDirectory: true) }
    /// Where the recordings of meetings are kept: on this Mac only, and not backed up.
    private static var meetingAudioDirectory: URL { yankSupportDirectory.appendingPathComponent("Meetings", isDirectory: true) }
    private static var yankSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Yank", isDirectory: true)
    }
    private static let applePlatform = "macOS"
    /// The panel is still closing when a command from it runs.
    private static let panelCloseDelay = Duration.milliseconds(250)

    private let dependencies: ClipboardDependencies
    private var clipboardWatcher: ClipboardWatcher?
    private var launcherWindowController: LauncherWindowController?
    private var caretLauncherWatcher: CaretLauncherWatcher?
    private var historyMemory: HistoryMemory?
    private(set) var savedStore: SavedStore?
    private(set) var noticeStore: NoticeStore?
    private var fileClips: FileClips?
    private(set) var savedLibrary: SavedLibrary?
    private var savedPanel: SavedPanelPresenter?
    private var featureCommands: FeatureCommands?
    private var holdToDictate: HoldToDictate?
    private var typedTextReceiver: TypedTextReceiver?
    private var meetingPanel: MeetingPanelPresenter?
    private var commandKeys: CommandKeys?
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
        // Resume baselines the pasteboard change count so copies made during a saved pause are skipped.
        if dependencies.settings.capturePaused { watcher.pause() }
        if !DebugSyncSettings.usesFixture { watcher.startWatching() }
        clipboardWatcher = watcher
        dependencies.hub.onFilesDropped = { [weak self] urls in await self?.fileClips?.add(urls).added ?? false }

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

        observerTokens.append(
            NotificationCenter.default.addObserver(forName: .yankAppLockDidLock,
                                                   object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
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
                    guard let self else { return }
                    self.updateTooltip()
                    self.dependencies.appStatus.appleDevices = self.cloudSync?.appleDevices ?? []
                }
            }
        )

        startSavedStores()
        let historyMemory = HistoryMemory()
        historyMemory.start(store: store, settings: dependencies.settings)
        self.historyMemory = historyMemory
        let lid = LidClosedAwake(directory: store.blobStore.storageDirectory.appendingPathComponent("KeepAwake", isDirectory: true))
        let agentAwake = KeepAwakeForAgents(
            settings: dependencies.settings, lid: lid,
            notices: { [weak self] in self?.noticeStore },
            account: { [weak self] in self?.dependencies.appStatus.serverSync }
        )
        Task { await lid.cleanUp() }
        let readAloud = ReadAloud()
        let speech = SpeechLibrary(directory: Self.speechDirectory, settings: dependencies.settings)
        dependencies.appStatus.speech = speech
        let dictation = Dictation(settings: dependencies.settings, speech: speech, clips: store,
                                  axPermission: dependencies.axPermission)
        holdToDictate = HoldToDictate(dictation: dictation)
        typedTextReceiver = TypedTextReceiver(
            settings: dependencies.settings, axPermission: dependencies.axPermission,
            notices: { [weak self] in self?.noticeStore },
            account: { [weak self] in self?.dependencies.appStatus.serverSync }
        )
        let commands = FeatureCommands(store: store, axPermission: dependencies.axPermission, keepAwakeForAgents: agentAwake,
            handOff: HandOffToAgent(directory: store.blobStore.storageDirectory.appendingPathComponent("HandOff", isDirectory: true)),
            save: savedLibrary.map(SaveCommand.init), dictation: dictation, speech: readAloud,
            showLauncher: { [weak self] in self?.launcherWindowController?.showWindow(nil) })
        featureCommands = commands
        let keys = CommandKeys { [weak commands] name in commands?.run(key: name) }
        keys.register()
        commandKeys = keys
        let launcher = LauncherModel(
            store: store, settings: dependencies.settings, axPermission: dependencies.axPermission, clipboardWatcher: watcher,
            openYankWindowSetting: dependencies.openYankWindow,
            onTimerChanged: { [weak hub = dependencies.hub] (timer: LauncherTimers.Running?) in hub?.showTimer(timer) },
            onKeepAwakeChanged: { [weak hub = dependencies.hub] running in hub?.showKeepAwake(running) },
            onKeepAwakeExpired: { [weak self] in self?.launcherWindowController?.keepAwakeExpired() },
            runYankCommand: { [weak self] command in
                switch command {
                case .settings: self?.openYankWindow()
                case .note: self?.savedPanel?.newNote()
                case .voiceMemo:
                    if self?.isMeetingInProgress == false { self?.savedPanel?.showsVoiceMemo = true }
                case .meeting: self?.meetingPanel?.toggle()
                case .digest: self?.showDigest()
                default: self?.featureCommands?.run(command)
                }
            },
            historyMemory: historyMemory,
            showHistoryClip: { [weak self] id in self?.openPanel(focusing: id) }
        )
        launcherModel = launcher
        launcher.dropFileClips = { [weak self] urls in
            await self?.fileClips?.add(urls) ?? .init(failed: true)
        }
        launcher.noticeStore = noticeStore
        launcher.keepsAgentsAwake = { [weak agentAwake] in agentAwake?.isOn == true }
        if let savedLibrary {
            let panel = SavedPanelPresenter(library: savedLibrary, settings: dependencies.settings.launcherAI,
                                            speech: readAloud, speechLibrary: speech, present: { [weak launcher] in
                if launcher?.isOpen == false { launcher?.presentLauncher?() }
            })
            savedPanel = panel
            launcher.savedPanel = panel
            let recorder = MeetingRecorder(settings: dependencies.settings, speech: speech, library: savedLibrary,
                                           audioRoot: Self.meetingAudioDirectory,
                                           recordingChanged: { [weak hub = dependencies.hub] in hub?.showRecordingCall($0) })
            let meetings = MeetingPanelPresenter(recorder: recorder, saved: panel,
                                                 present: { [weak launcher] in
                if launcher?.isOpen == false { launcher?.presentLauncher?() }
            })
            meetingPanel = meetings
            launcher.meetingPanel = meetings
            launcher.openSavedItem = { [weak panel] record in panel?.open(record) }
            launcher.savedLibrary = savedLibrary
        }
        let launcherWindow = LauncherWindowController(
            store: store, model: launcher, hub: dependencies.hub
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
                library: { [weak launcher] in launcher?.library ?? LauncherLibrary() }
            )
        }

        configureSyncServices(launcher: launcher)

        dependencies.hub.setPrimaryPanelProvider { [weak self] in self?.makePrimaryPanel() }
        dependencies.hub.showCapturePaused(watcher.isPaused)
        observerTokens.append(
            NotificationCenter.default.addObserver(forName: SettingsManager.toolDidChange,
                                                   object: nil, queue: .main) { [weak self] notification in
                guard let id = notification.object as? YankTool.ID else { return }
                MainActor.assumeIsolated {
                    if id == .clipboard { self?.applyCapturePause() }
                }
            }
        )

        registerHotkey()
        observerTokens.append(
            NotificationCenter.default.addObserver(
                forName: .yankHotkeyChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.registerHotkey()
                    self.updateTooltip()
                }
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

    var isMeetingInProgress: Bool { meetingPanel?.isInProgress == true }

    /// Ends the call being recorded or finished, if there is one, and keeps it in Saved. The quit waits for this.
    func finishMeetingForQuit() async {
        await meetingPanel?.finishForQuit()
    }

    func stop() {
        serverRestoreTask?.cancel()
        serverSync?.stop()
        dependencies.appStatus.serverSync = nil
        dependencies.appStatus.changeSyncRoute = nil
        tearDownCloudSync()
        observerTokens.forEach { NotificationCenter.default.removeObserver($0) }
        observerTokens.removeAll()
        clipboardWatcher?.stopWatching()
        clipboardWatcher = nil
        PasteController.cancelPendingPaste()
        store.discardExpiringClips(among: Set(store.expiringClips.map(\.item.id)))
        dependencies.hotkeys.unregister()
        commandKeys?.unregister()
        commandKeys = nil
        featureCommands?.keepAwakeForAgents.stop()
        savedPanel?.close()
        savedPanel = nil
        meetingPanel = nil
        fileClips?.stopExpiring()
        featureCommands = nil
        caretLauncherWatcher?.stop()
        caretLauncherWatcher = nil
        dependencies.appStatus.mcpServer?.stop()
        dependencies.appStatus.mcpServer = nil
        launcherWindowController?.close()
        launcherWindowController = nil
        launcherModel = nil
        dependencies.hub.setPrimaryPanelProvider(nil)
        // Visual reset only: quitting and the update relaunch keep the saved pause.
        dependencies.hub.showCapturePaused(false)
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

    /// Opens the Saved items and notices, then turns what the old file shelf held into file clips and keeps
    /// deleting the file clips that are past "Keep clips for".
    private func startSavedStores() {
        let root = store.blobStore.storageDirectory
        let savedStore = SavedStore(directory: root.appendingPathComponent("Saved", isDirectory: true))
        let noticeStore = NoticeStore(directory: root.appendingPathComponent("Notices", isDirectory: true))
        self.savedStore = savedStore
        self.noticeStore = noticeStore
        let savedLibrary = SavedLibrary(store: savedStore)
        self.savedLibrary = savedLibrary
        do {
            try noticeStore.loadIfNeeded()
            deleteExpiredNotices()
            observerTokens.append(
                NotificationCenter.default.addObserver(forName: .yankNoticesReplaced, object: noticeStore, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.deleteExpiredNotices() }
                }
            )
        } catch {
            Log.store.error("Could not read notices from this Mac.")
        }
        do {
            try savedStore.loadIfNeeded()
        } catch {
            Log.store.error("Could not read Saved items from this Mac.")
            return
        }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let files = FileClips(library: savedLibrary, clips: store, applicationSupport: support)
        fileClips = files
        let settings = dependencies.settings
        Task {
            await files.migrateShelf()
            files.startExpiring { settings.captureSettings.retentionMinutes }
        }
    }

    /// Every device deletes the notices that have expired, at launch and after each notices sync.
    private func deleteExpiredNotices() {
        do { try noticeStore?.deleteExpired(now: Date()) }
        catch { Log.store.error("Could not delete expired notices.") }
    }

    private func configureSyncServices(launcher: LauncherModel) {
        guard !DebugSyncSettings.usesFixture else { return }
        if let bundleIdentifier = Bundle.main.bundleIdentifier, let historyMemory, let savedStore, let noticeStore {
            do {
                let directory = store.blobStore.storageDirectory.appendingPathComponent("ServerSync", isDirectory: true)
                let vault = try makeSyncSeedVault(directory: directory, bundleIdentifier: bundleIdentifier)
                let deviceKeys = try makeSyncDeviceKeyStore(directory: directory, bundleIdentifier: bundleIdentifier)
                let grants = try makeSyncGrantStore(directory: directory, bundleIdentifier: bundleIdentifier)
                let requestHeaders = try KeychainSyncRequestHeaderStore(bundleIdentifier: bundleIdentifier)
                dependencies.appStatus.serverSync = ServerSyncController(
                    store: store, settings: dependencies.settings, launcher: launcher, memory: historyMemory,
                    saved: savedStore, notices: noticeStore, directory: directory, vault: vault, deviceKeys: deviceKeys, grants: grants,
                    requestHeaders: requestHeaders
                )
                dependencies.appStatus.serverSync?.receiveTypedTextLAN = { [weak self] notice, openingAccount in
                    await self?.typedTextReceiver?.receiveLAN(notice, openedWith: openingAccount) ?? false
                }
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
            if serverSync.recoveryKey != nil {
                self?.openYankWindow(.devices)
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

    func installSetupShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        guard shortcut != SpotlightShortcut.current() else { return false }
        dependencies.hotkeys.unregister()
        guard bindShortcut(shortcut) else {
            registerHotkey()
            return false
        }
        dependencies.appStatus.hotkeyRegistrationFailed = false
        updateHubShortcutAttention()
        return true
    }

    /// Opens the panel again once it has closed, with the morning card at the top.
    private func showDigest() {
        launcherModel?.requestDigest()
        Task { [weak self] in
            do { try await Task.sleep(for: Self.panelCloseDelay) } catch { return }
            self?.openPanel()
        }
    }

    private func registerHotkey() {
        defer { updateHubShortcutAttention() }
        let registered = bindShortcut(dependencies.settings.openShortcut)
        dependencies.appStatus.hotkeyRegistrationFailed = !registered
        if !registered {
            Log.hotkey.warning("Global hotkey registration failed — conflicting app or permission denied.")
        }
    }

    private func bindShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        if shortcut == SpotlightShortcut.current() {
            dependencies.hotkeys.unregister()
            return false
        }
        return dependencies.hotkeys.registerHeld(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, onPress: { [weak self] time in
            guard let self, !recordRegisteredShortcut(shortcut) else { return }
            if let hold = holdToDictate, hold.isEnabled, launcherWindowController?.isShowing != true {
                hold.press(at: time) { [weak self] time in self?.handleGlobalShortcut(at: time) }
            } else {
                handleGlobalShortcut(at: time)
            }
        }, onRelease: { [weak self] _ in
            self?.holdToDictate?.release()
        })
    }

    private func recordRegisteredShortcut(_ shortcut: ShortcutCandidate) -> Bool {
        dependencies.recordRegisteredShortcut(shortcut)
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
            sync.enableEncryptionRollout(
                deviceID: DeviceIdentity.current,
                device: SyncAppleDeviceDescription(name: ThisMac.name, platform: Self.applePlatform),
                statusReporter: self.store
            )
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
        dependencies.appStatus.appleDevices = []
        cloudSyncDidStart = false
        NSApp.unregisterForRemoteNotifications()
        if let reason {
            store.markSyncUnavailable(reason: reason)
        } else {
            store.clearSyncProgress()
        }
    }

    private func handleGlobalShortcut(at time: TimeInterval) {
        AppLockController.shared.checkIdleExpiry()
        launcherWindowController?.handleGlobalShortcut(at: time)
    }

    func openPanel(focusing clipID: UUID? = nil) {
        launcherWindowController?.showWindow(nil)
        if let clipID { launcherModel?.select(clip: clipID) }
    }

    private func updateTooltip() {
        dependencies.hub.setTooltip(
            headline: "Yank",
            syncProblem: syncSummary.problemLine,
            hint: "Click to open the Yank menu"
        )
    }

    // MARK: - Hub command panel

    private var syncSummary: HubSyncSummary {
        HubSyncSummary(
            status: store.syncStatus,
            failureKind: store.syncFailureKind,
            waitingCount: store.visibleWaitingClips.count
        )
    }

    private func makePrimaryPanel() -> HubPrimaryPanel {
        let settings = dependencies.settings
        let status = dependencies.appStatus
        let fixShortcut: @MainActor () -> Void = { [weak self] in
            self?.openYankWindow(.general, setting: LauncherSetting.launcher.rawValue)
        }
        let allowSleep: @MainActor () -> Void = { [weak self] in self?.launcherWindowController?.allowSleepFromMenu() }
        return HubPrimaryPanel(
            isPaused: clipboardWatcher?.isPaused ?? false,
            sync: syncSummary,
            openShortcut: settings.openShortcut,
            onOpen: { [weak self] (app: NSRunningApplication?) in
                self?.launcherWindowController?.showWindow(nil, targeting: app)
            },
            onTogglePause: { [weak self] in
                guard let self else { return }
                dependencies.settings.setCapturePaused(!dependencies.settings.capturePaused)
            },
            onFixShortcut: status.hotkeyRegistrationFailed ? fixShortcut : nil,
            onSettings: { [weak self] in self?.openYankWindow() },
            onSyncNow: { [weak self] in self?.syncNow() },
            onAllowSleep: launcherModel?.isKeepingAwake == true ? allowSleep : nil
        )
    }

    private func updateHubShortcutAttention() {
        let status = dependencies.appStatus
        dependencies.hub.showShortcutProblem(status.hotkeyRegistrationFailed)
    }

    private func applyCapturePause() {
        let paused = dependencies.settings.capturePaused
        if let watcher = clipboardWatcher {
            if paused {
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
