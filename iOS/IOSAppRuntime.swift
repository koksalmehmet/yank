// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Observation
import UIKit

/// Resolve the runtime outside the scene because iOS can launch the app for a CloudKit push without opening a window.
@MainActor
@Observable
final class IOSAppRuntime {
    static let shared = IOSAppRuntime()

    let store: ClipStore
    let settings: IOSSettings
    let syncController: IOSCloudSyncController
    let library: IOSLauncherLibraryStore
    let saved: IOSSavedStore
    let notices: IOSNoticeStore
    let typingLAN = IOSTypedTextLANBrowser(recoverInterfaces: true)
    let dictation: IOSDictationSession
    let meeting: IOSMeetingRecorder
    let calls = IOSCallWatcher()
    private var libraryLoad: Task<Void, Never>?
    let serverSync: ServerSyncController?
    let serverSyncStorageError: SyncError?
    let push = IOSServerPush()
    private(set) var isForeground = false
    private var serverTask: Task<Void, Never>?
    private var serverWakeTask: Task<IOSSyncRunOutcome, Never>?
    private var serverStartID: UUID?
    private var digestTask: Task<Void, Never>?
    struct ControlSaveFeedback: Equatable, Sendable {
        let id: UUID
        let outcome: ExplicitClipboardSaveOutcome
    }

    private var sentClip: (account: Data, clip: UUID)?
    private(set) var controlSaveFeedback: ControlSaveFeedback?
    private(set) var isChangingSyncRoute = false
    private var protectedDataObserver: NSObjectProtocol?
    private var didSettleSettings = false

    private static func makeSyncSeedVault(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncSeedVault {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileVault(directory: directory) }
        #endif
        return try KeychainSyncSeedVault(bundleIdentifier: bundleIdentifier)
    }

    private static func makeSyncDeviceKeyStore(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncDeviceKeyStore {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileDeviceKeyStore(directory: directory) }
        #endif
        return try KeychainSyncDeviceKeyStore(bundleIdentifier: bundleIdentifier)
    }

    private static func makeSyncGrantStore(directory: URL, bundleIdentifier: String) throws(SyncError) -> any SyncGrantStore {
        #if DEBUG
        if DebugSyncSettings.usesFileVault { return DebugSyncFileGrantStore(directory: directory) }
        #endif
        return try KeychainSyncGrantStore(bundleIdentifier: bundleIdentifier)
    }

    private init() {
        let appGroup = AppGroupContext.live()
        let store = ClipStore(context: appGroup, deferHistoryLoad: true)
        // Do not seed defaults until hydration can distinguish missing values from protected storage.
        let settings = IOSSettings(defaults: appGroup?.defaults, defaultsMayBeUnreadable: true)
        self.store = store
        self.settings = settings
        let library = IOSLauncherLibraryStore(container: appGroup?.container)
        self.library = library
        let saved = IOSSavedStore(container: appGroup?.container)
        let notices = IOSNoticeStore(container: appGroup?.container)
        self.saved = saved
        self.notices = notices
        let dictation = IOSDictationSession(settings: settings)
        self.dictation = dictation
        self.meeting = IOSMeetingRecorder(saved: saved, settings: settings, dictation: dictation)
        self.syncController = IOSCloudSyncController(store: store, settings: settings, library: library)
        if let appGroup {
            do throws(SyncError) {
                guard let identifier = Bundle.main.bundleIdentifier else { throw .invalidPayload }
                let directory = appGroup.containerURL.appendingPathComponent("ServerSync", isDirectory: true)
                let vault = try Self.makeSyncSeedVault(directory: directory, bundleIdentifier: identifier)
                let deviceKeys = try Self.makeSyncDeviceKeyStore(directory: directory, bundleIdentifier: identifier)
                let grants = try Self.makeSyncGrantStore(directory: directory, bundleIdentifier: identifier)
                let requestHeaders = try KeychainSyncRequestHeaderStore(bundleIdentifier: identifier)
                self.serverSync = ServerSyncController(
                    store: store, settings: IOSSyncedSettingsBridge(settings: settings, store: store),
                    directory: directory, vault: vault, deviceKeys: deviceKeys, grants: grants,
                    requestHeaders: requestHeaders, deviceDescription: IOSDeviceWords.name,
                    deviceProfile: { () throws(SyncError) -> SyncDeviceProfile in
                        try SyncDeviceProfile(name: UIDevice.current.name, platform: .iOS)
                    }, makeLauncher: { _ in
                        try library.loadIfNeeded()
                        return library
                    }, makeSaved: { _ in
                        try saved.loadIfNeeded()
                        return saved
                    }, makeNotices: { _ in
                        try notices.loadIfNeeded()
                        return notices
                    }
                )
                self.serverSyncStorageError = nil
                self.serverSync?.push = push
                self.serverSync?.suspend()
            } catch {
                self.serverSync = nil
                self.serverSyncStorageError = error
            }
        } else {
            self.serverSync = nil
            self.serverSyncStorageError = nil
        }
        // Foreground recovery also handles missed protected-data notifications.
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverProtectedStorage()
            }
        }
        dictation.sendToComputer = { [weak self] text, computer in
            await self?.sendInBackground(text, toComputerID: computer)
        }
        dictation.typingTagWindowDidChange = { [weak self] in
            Task { await self?.publishDictationDestinations() }
        }
        YankControlActionBridge.shared.registerSaveClipboardHandler { [weak self] in
            guard let self else { return .deniedOrFailed }
            return await self.saveClipboardExplicitly()
        }
    }

    /// Load settings before deciding whether a background push should start CloudKit sync.
    var remoteChangeHandler: () async -> IOSSyncRunOutcome {
        { [self] in
            await hydrate()
            guard settings.syncRoute == .icloud else { return .noData }
            return await syncController.handleRemoteChange()
        }
    }

    func setForeground(_ active: Bool) {
        guard active != isForeground else { return }
        isForeground = active
        if active {
            Task {
                await importSharedSaves()
                refreshDigest()
            }
            serverWakeTask?.cancel()
            if didSettleSettings { push.retryPendingRevocations() }
            startServerSync()
        } else {
            typingLAN.stop()
            refreshDigest()
            serverTask?.cancel()
            serverStartID = nil
            serverSync?.suspend()
        }
    }

    /// Sets up the morning card for the next time it is due. It runs in a short background task so it still
    /// finishes when the app is being left.
    func refreshDigest() {
        digestTask?.cancel()
        let scheduler = IOSDigestScheduler(saved: saved, notices: notices, settings: settings, history: store)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Daily digest")
        digestTask = Task {
            await scheduler.refresh()
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }

    /// Imports the pages and files the share sheet left for Saved.
    private func importSharedSaves() async {
        guard let inbox = AppGroupContainer.live()?.savedInbox else { return }
        if await IOSPageSaver(store: saved).importQueued(from: inbox) > 0 {
            settings.recordSuccessfulCaptureMethods(from: ["Share"])
        }
    }

    private func startServerSync() {
        guard isForeground, didSettleSettings, !store.isAwaitingFirstUnlock, settings.syncRoute == .yourServer,
              serverStartID == nil, let serverSync else { return }
        let id = UUID()
        let previous = serverTask
        let wake = serverWakeTask
        serverStartID = id
        serverTask = Task { [weak self] in
            await previous?.value
            _ = await wake?.value
            guard let self, self.serverStartID == id else { return }
            defer {
                if self.serverStartID == id {
                    self.serverStartID = nil
                    self.serverTask = nil
                }
            }
            guard !Task.isCancelled, self.isForeground, UIApplication.shared.applicationState != .background,
                  self.settings.syncRoute == .yourServer else { return }
            await self.prepareServerSyncFiles()
            guard !Task.isCancelled, self.isForeground, self.settings.syncRoute == .yourServer else { return }
            await serverSync.resume()
            guard !Task.isCancelled, self.isForeground else { return }
            await self.publishDictationDestinations()
        }
    }

    func changeSyncRoute(to route: SyncRoute) async -> Bool {
        let previous = settings.syncRoute
        guard previous != route else { return true }
        guard isForeground, !isChangingSyncRoute, !settings.storageUnavailable,
              route != .yourServer || serverSync != nil else { return false }
        isChangingSyncRoute = true
        defer { isChangingSyncRoute = false }
        if previous == .yourServer {
            await serverTask?.value
            guard isForeground, !Task.isCancelled, let serverSync else { return false }
            do {
                try library.loadIfNeeded()
            } catch {
                clipStoreLog.error("Could not preserve the library before leaving server sync.")
                return false
            }
            guard await serverSync.leave() else { return false }
            settings.clearServerAddressDraft()
            sentClip = nil
        }
        settings.setSyncRoute(route)
        if route != .yourServer { await publishDictationDestinations() }
        if route == .off { syncController.stop() }
        if route == .yourServer {
            syncController.stop(markUnavailable: false)
            store.prepareForServerSync()
            startServerSync()
        }
        return true
    }

    func refreshSync() async {
        if settings.syncRoute != .yourServer {
            await syncController.refreshForeground()
        }
    }

    func handleServerWake() async -> IOSSyncRunOutcome {
        guard push.isAvailable, serverWakeTask == nil, !isForeground else { return .noData }
        let task = Task {
            await hydrate()
            guard !Task.isCancelled, !isForeground, !store.isAwaitingFirstUnlock,
                  !store.storageUnavailable, settings.syncRoute == .yourServer,
                  let serverSync else { return IOSSyncRunOutcome.noData }
            await prepareServerSyncFiles()
            guard !Task.isCancelled, !isForeground, settings.syncRoute == .yourServer else { return .noData }
            let previous = store.items
            let previousLibrary = library.libraryForSync
            let result: SyncPassResult?
            do {
                result = try await serverSync.syncForPush()
            } catch {
                if !Task.isCancelled { clipStoreLog.error("Could not sync after a server wake.") }
                do { try await store.flushServerWakeWrites() }
                catch { clipStoreLog.error("Could not save history after a server wake.") }
                return .failed
            }
            guard let result else { return .noData }
            do { try await store.flushServerWakeWrites() }
            catch {
                clipStoreLog.error("Could not save history after a server wake.")
                return .failed
            }
            refreshDigest()
            if store.items != previous || library.libraryForSync != previousLibrary { return .newData }
            return result.issues.isEmpty && result.retirement == nil ? .noData : .failed
        }
        serverWakeTask = task
        defer { serverWakeTask = nil }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func openSentClip(_ messageID: String) async {
        let clip = push.clipID(for: messageID)
        await hydrate()
        guard settings.syncRoute == .yourServer, let clip else { return }
        sentClip = clip
        serverSync?.syncNow()
    }

    var syncedSentClipID: UUID? {
        guard let sentClip, case .active(let accountID, _) = serverSync?.accountStatus,
              sentClip.account == accountID, serverSync?.recoveryKey == nil,
              PendingDeletePolicy.visibleItems(store.items, pending: store.pendingDeletion)
                .contains(where: { $0.id == sentClip.clip }) else { return nil }
        return sentClip.clip
    }

    func takeSyncedSentClip() -> UUID? {
        guard let id = syncedSentClipID else { return nil }
        sentClip = nil
        return id
    }

    func takeControlSaveFeedback() -> ExplicitClipboardSaveOutcome? {
        guard let feedback = controlSaveFeedback else { return nil }
        controlSaveFeedback = nil
        return feedback.outcome
    }

    func saveClipboardExplicitly() async -> ExplicitClipboardSaveOutcome {
        await hydrate()
        guard !store.storageUnavailable, !store.isAwaitingFirstUnlock else {
            let outcome: ExplicitClipboardSaveOutcome = .deniedOrFailed
            controlSaveFeedback = ControlSaveFeedback(id: UUID(), outcome: outcome)
            return outcome
        }

        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        let types = pasteboard.types
        let isOwned = store.pasteboardHasMatchingOriginTag(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            pasteboardTypes: types,
            readData: { pasteboard.data(forPasteboardType: $0) }
        )
        let captureDecision = CapturePolicy(excludedBundleIDs: []).decide(
            frontmostBundleID: nil,
            pasteboardTypes: types
        )

        let rawOutcome = await IOSForegroundRefreshCoordinator.shared.processPasteboardOutcome(
            pasteboardChangeCount: changeCount,
            pasteboardTypes: types,
            isAutomaticCaptureAuthorized: { true },
            currentPasteboardChangeCount: { pasteboard.changeCount },
            isPasteboardOwnedByThisInstallation: { isOwned },
            readText: { pasteboard.string },
            capture: { [store] text, generation, hasRichContent in
                await store.captureForegroundText(
                    text,
                    pasteboardGeneration: generation,
                    hasRichContent: hasRichContent
                )
            },
            readImage: {
                await PasteboardImageReader.read(from: pasteboard, types: types)
            },
            captureImage: { [store] pngData, generation in
                await store.captureForegroundImage(pngData, pasteboardGeneration: generation)
            },
            retryPendingCapture: { [store] generation in
                await store.retryPendingForegroundCapture(pasteboardGeneration: generation)
            }
        )

        let outcome: ExplicitClipboardSaveOutcome
        switch rawOutcome {
        case .durable:
            outcome = .saved
        case .alreadyHandled:
            if isOwned {
                outcome = .alreadySaved
            } else if captureDecision == .skipConcealed {
                outcome = .ignored
            } else if !PasteboardAcknowledgement.hasTextRepresentation(in: types)
                        && !PasteboardAcknowledgement.prefersImage(in: types) {
                outcome = .empty
            } else {
                outcome = .alreadySaved
            }
        case .noText:
            outcome = .empty
        case .terminalPolicyRejection:
            if isOwned {
                outcome = .alreadySaved
            } else if captureDecision == .skipConcealed {
                outcome = .ignored
            } else if PasteboardAcknowledgement.prefersImage(in: types) {
                outcome = .deniedOrFailed
            } else {
                outcome = .empty
            }
        case .retryableFailure:
            outcome = .deniedOrFailed
        }

        controlSaveFeedback = ControlSaveFeedback(id: UUID(), outcome: outcome)
        return outcome
    }

    func retrySync() async {
        if settings.syncRoute == .yourServer {
            serverSync?.syncNow()
        } else {
            await syncController.start(force: true)
        }
    }

    func keepLocalOnly(_ ids: [UUID]) {
        if settings.syncRoute == .yourServer {
            serverSync?.keepClipsLocal(Set(ids))
        } else {
            syncController.keepLocalOnly(clipIDs: ids)
        }
    }

    /// Wait for device unlock before seeding settings or finishing setup.
    func hydrate() async {
        await store.hydrate()
        guard !store.isAwaitingFirstUnlock else { return }
        loadLibrary()
        await migrateSaved()
        guard !didSettleSettings else { return }
        didSettleSettings = true
        settings.reloadAfterDefaultsReadable()
        applyReloadedAppLockSettings()
        reconcilePushRegistration()
        if let context = AppGroupContext.live() {
            Task { await RemovedFeatureCleanup.run(in: context) }
        }
        if !store.items.isEmpty {
            settings.completeCaptureSetup()
        }
        startServerSync()
    }

    /// Moves pinned, bookmarked and tagged clips into Saved. It saves the library first, so a stop in between only repeats the move.
    private func migrateSaved() async {
        await libraryLoad?.value
        guard library.isReady else { return }
        let outcome: SavedMigration.Outcome
        do {
            outcome = SavedMigration.migrate(clips: store.items, library: library.libraryForSync, now: try ItemTime(.now).date)
        } catch {
            clipStoreLog.error("Could not read the time to move clips into Saved.")
            return
        }
        guard !outcome.releasedClips.isEmpty else { return }
        do {
            try library.replaceLibraryForSync(outcome.library)
        } catch {
            clipStoreLog.error("Could not save the clips moved into Saved.")
            return
        }
        let released = Dictionary(outcome.releasedClips.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        store.mutate { items in
            for index in items.indices {
                if let clip = released[items[index].id] { items[index] = clip }
            }
        }
    }

    func recoverProtectedStorage() {
        loadLibrary()
        guard store.retryStorageIfUnreadable() else { return }
        didSettleSettings = true
        settings.reloadAfterDefaultsReadable()
        applyReloadedAppLockSettings()
        reconcilePushRegistration()
        if let context = AppGroupContext.live() {
            Task { await RemovedFeatureCleanup.run(in: context) }
        }
        if !store.items.isEmpty {
            settings.completeCaptureSetup()
        }
        startServerSync()
    }

    private func applyReloadedAppLockSettings() {
        let appLock = IOSAppLock.shared
        guard appLock.isEnabled != settings.appLockEnabled || appLock.timeout != settings.appLockTimeout else { return }
        appLock.configure(enabled: settings.appLockEnabled, timeout: settings.appLockTimeout)
    }

    private func loadLibrary() {
        guard !library.isReady, libraryLoad == nil else { return }
        libraryLoad = Task { [weak self] in
            guard let self else { return }
            defer { libraryLoad = nil }
            do { try await library.prepareLibraryForCloudSync() }
            catch { clipStoreLog.error("Could not read the launcher library.") }
        }
    }

    private func prepareServerSyncFiles() async {
        await libraryLoad?.value
        do { try await store.prepareSourcesForCloudSync() }
        catch { clipStoreLog.error("Could not prepare clip sources.") }
        do { try notices.deleteExpired(now: IOSSavedStore.now()) }
        catch { clipStoreLog.error("Could not delete expired notices.") }
    }

    private func reconcilePushRegistration() {
        if settings.syncRoute != .yourServer { push.deactivate() }
        push.retryPendingRevocations()
    }
}
