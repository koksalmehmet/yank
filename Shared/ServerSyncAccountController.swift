// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

struct ServerSyncSetupIssue: Error, Equatable {
    enum Field: Hashable { case address, token, pairingCode, recoveryKey }

    let field: Field
    let message: String

    static let invalidAddress = Self(field: .address, message: "That is not a valid https address.")
    static let httpsRequired = Self(field: .address, message: "Use an https address.")
    static let offline = Self(field: .address, message: "No internet connection.")
    static let unreachable = Self(field: .address, message: "Could not reach the server.")

    static func parseAddress(_ value: String) throws(Self) -> SyncServerAddress {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        do { return try SyncServerAddress(address) }
        catch {
            if address.lowercased().hasPrefix("http://"),
               (try? SyncServerAddress("https://" + address.dropFirst("http://".count))) != nil {
                throw .httpsRequired
            }
            throw .invalidAddress
        }
    }
}

enum ServerSyncKeyChangePresentation: Equatable {
    case progress(message: String, fraction: Double)
    case cancelling, finishing, failed
}

@MainActor
@Observable
final class ServerSyncController {
    private static let rotationRetryMinimum: UInt64 = 5
    private static let libraryRotationRetryBaseSeconds: UInt64 = 5
    private static let libraryRotationRetryMaxSeconds: UInt64 = 300
    private static let libraryRotationRetryMaxExponent = 6
    private static let libraryRotationMaxAttempts = 3
    private static let webClientAddressDefaultsKey = "YankWebClientAddress"
    private static let pairingDigitsFeature = "pairing-2"
    private(set) var accountStatus: SyncAccountStatus = .empty
    private(set) var status: SyncEngineStatus = .idle
    private(set) var statusMessage: String?
    private(set) var serverAddress = ""
    private(set) var webClientAddress = ""
    private(set) var accountIDHex: String?
    private(set) var devices: [SyncDeviceRecord] = []
    private(set) var inboxTokens: [SyncInboxToken] = []
    private(set) var inboxTokensLoading = false
    let sharedLibraryStore: SharedLibraryStore
    var sharedLibraries: [SharedSnippetLibrary] { sharedLibraryStore.libraries }
    private(set) var librarySyncIssues: [String: String] = [:]
    private(set) var deviceID: Data?
    private(set) var lastSynced: Date?
    private(set) var isPerformingAction = false
    private(set) var isRestoring = false
    var isBusy: Bool { isPerformingAction || isRestoring }
    var acceptsActions: Bool { lifecycle.canRun }
    var canEditRequestHeaders: Bool { requestHeaders != nil }
    private(set) var setupIssue: ServerSyncSetupIssue?
    private(set) var actionError: String?
    private(set) var pairingOffer: SyncPairingCodePresentation?
    private(set) var pairingConfirmation: SyncPairingConfirmationPresentation?
    /// Pairing 2: the six digits the host also shows.
    private(set) var pairingCheck: SyncPairingCheck?
    /// Pairing 2, host side: the devices that asked to join through the current code.
    private(set) var pairingCandidates: [SyncPairingCandidate] = []
    /// Pairing 2, host side: the device whose six digits are on screen.
    private(set) var pairingChosen: SyncPairingCandidate?
    /// Whether the current code is approved by comparing six digits, not by typing a confirmation.
    private(set) var pairingMatchesDigits = false
    /// Every device signed in on the server, browsers included. Nil until it has been loaded.
    private(set) var serverDevices: SyncServerDeviceList?
    private(set) var pairingMismatch = false
    private(set) var pairingApproved = false
    private(set) var recoveryKey: SyncRecoveryPresentation?
    private(set) var recoveryKeyFromKeyChange = false
    private var lastKeyCheck = Date.distantPast
    private static let keyCheckInterval: TimeInterval = 60
    private(set) var keyChange: ServerSyncKeyChangePresentation?
    private(set) var inboxArrivalPulse = 0
    #if os(macOS)
    private let arrivalHUD = YankActionHUD()
    #endif

    private struct AccountRuntime {
        let coordinator: SyncAccountCoordinator
        let clips: ClipsAdapter
        let launcher: any LauncherLibrarySyncStore
        let memory: (any HistoryMemorySyncStore)?
        let reporting: ServerSyncReporting
    }

    private struct EngineRun {
        let engine: SyncEngine
        let run: Task<Void, Never>
        let events: Task<Void, Never>
    }

    private struct AccountAction {
        let reportsInterruption: Bool
        let cancel: () -> Void
        let wait: () async -> Void
    }

    private let store: any SyncableStore & SyncIssueReporting
    private let settings: any SyncedSettingsStore
    private let makeLauncher: (URL) throws -> any LauncherLibrarySyncStore
    private let makeMemory: ((URL) throws -> any HistoryMemorySyncStore)?
    private let deviceProfile: () throws(SyncError) -> SyncDeviceProfile
    private let deviceDescription: String
    private let directory: URL
    private let vault: any SyncSeedVault
    private let deviceKeys: any SyncDeviceKeyStore
    private let grants: any SyncGrantStore
    private let requestHeaders: KeychainSyncRequestHeaderStore?
    @ObservationIgnored private var account: AccountRuntime?
    @ObservationIgnored private var engineRun: EngineRun?
    @ObservationIgnored private var drainingEngine: Task<Void, Never>?
    @ObservationIgnored private var engineSignal: Task<Void, Never>?
    @ObservationIgnored private var engineSignalPending = false
    @ObservationIgnored private var launcherObservationPending = false
    @ObservationIgnored private var engineID: UUID?
    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var pairingPoll: Task<Void, Never>?
    @ObservationIgnored private var pairingWithoutResponse = false
    @ObservationIgnored private var rotation: Task<Void, Never>?
    @ObservationIgnored private var rotationAccountID: Data?
    @ObservationIgnored private var rotationCancellationRequested = false
    @ObservationIgnored private var rotationCancelInFlight = false
    @ObservationIgnored private var action: AccountAction?
    @ObservationIgnored private var actionInterrupted = false
    @ObservationIgnored private var librarySyncTask: Task<Void, Never>?
    @ObservationIgnored private var librarySyncAgain = false
    @ObservationIgnored private var pendingLibraryRotations: Set<UUID> = []
    @ObservationIgnored private var libraryRetryTask: Task<Void, Never>?
    @ObservationIgnored private var libraryRetryAttempts = 0
    @ObservationIgnored private var libraryOperationBusy = false
    @ObservationIgnored private var libraryOperationWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifecycle = SyncForegroundLifecycle.ready
    private var stopped: Bool { lifecycle.isStopped }
    private var suspended: Bool { !lifecycle.canRun }
    #if os(iOS)
    var push: IOSServerPush?
    #endif

    init(store: any SyncableStore & SyncIssueReporting, settings: any SyncedSettingsStore,
         directory: URL, vault: any SyncSeedVault, deviceKeys: any SyncDeviceKeyStore,
         grants: any SyncGrantStore, requestHeaders: KeychainSyncRequestHeaderStore, deviceDescription: String,
         deviceProfile: @escaping () throws(SyncError) -> SyncDeviceProfile,
         makeLauncher: @escaping (URL) throws -> any LauncherLibrarySyncStore,
         makeMemory: ((URL) throws -> any HistoryMemorySyncStore)? = nil) {
        self.store = store
        self.settings = settings
        self.directory = directory
        self.vault = vault
        self.deviceKeys = deviceKeys
        self.grants = grants
        #if DEBUG
        self.requestHeaders = DebugSyncSettings.usesFileVault ? nil : requestHeaders
        #else
        self.requestHeaders = requestHeaders
        #endif
        self.deviceDescription = deviceDescription
        self.deviceProfile = deviceProfile
        self.makeLauncher = makeLauncher
        self.makeMemory = makeMemory
        self.sharedLibraryStore = SharedLibraryStore(directory: directory)
        if let saved = UserDefaults.standard.string(forKey: Self.webClientAddressDefaultsKey),
           let parsed = try? ServerSyncSetupIssue.parseAddress(saved) {
            self.webClientAddress = ClipShareLink.canonicalOrigin(parsed.text)
        }
    }

    var webClientOriginForLinks: String? {
        guard !webClientAddress.isEmpty else { return nil }
        if !serverAddress.isEmpty && ClipShareLink.apiHostCoveredByClient(
            webClientOrigin: webClientAddress, serverAddress: serverAddress
        ) {
            return nil
        }
        return webClientAddress
    }

    @discardableResult
    func setWebClientAddress(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            webClientAddress = ""
            UserDefaults.standard.removeObject(forKey: Self.webClientAddressDefaultsKey)
            return nil
        }
        do {
            let parsed = try ServerSyncSetupIssue.parseAddress(trimmed)
            let canonical = ClipShareLink.canonicalOrigin(parsed.text)
            if !serverAddress.isEmpty && ClipShareLink.apiHostCoveredByClient(
                webClientOrigin: canonical, serverAddress: serverAddress
            ) {
                return ClipShareLink.separateHostMessage
            }
            webClientAddress = canonical
            UserDefaults.standard.set(canonical, forKey: Self.webClientAddressDefaultsKey)
            return nil
        } catch {
            return error.message
        }
    }

    isolated deinit { stop() }

    func restore() async {
        await runAction(returning: (), restoring: true) {
            await self.restoreAccount()
        }
    }

    private func restoreAccount() async {
        do {
            try await finishLeaving()
            let coordinator = try openAccount().coordinator
            let incoming = await coordinator.incomingPairing != nil
            guard !suspended, !Task.isCancelled else { return }
            try await refreshAccount(coordinator, preserveIncomingPairing: incoming || pairingWithoutResponse)
            guard !suspended, !Task.isCancelled else { return }
            switch accountStatus {
            case .empty:
                #if os(iOS)
                push?.deactivate()
                #else
                break
                #endif
            case .needsPairingAgain:
                store.markSyncedSettingsRead()
            case .settingUp:
                do {
                    _ = try await coordinator.resumeSetup()
                    try await refreshAccount(coordinator)
                    try await startEngine(coordinator)
                } catch SyncAccountError.enrollmentRequired {
                    break
                } catch { throw error }
            case .joining:
                do {
                    _ = try await coordinator.resumeJoin()
                } catch SyncAccountError.pairingAbandoned {
                    actionError = "That pairing ended. Start again with a new code."
                } catch { throw error }
                try await refreshAccount(coordinator)
                try await startEngine(coordinator)
            case .active:
                try await startEngine(coordinator)
            case .changingKey(let accountID, let stage):
                _ = scheduleRotation(coordinator, accountID: accountID, stage: stage)
            }
            guard !suspended, !Task.isCancelled else { return }
            await restorePairingAndKeyChange(coordinator)
        } catch {
            guard !stopped, !Task.isCancelled else { return }
            reportAccountFailure(.wrap(error))
            if case .active = accountStatus {} else { actionError = statusMessage }
        }
    }

    func suspend() {
        lifecycle.suspend()
        #if os(iOS)
        push?.pause()
        #endif
        assignRecoveryKey(nil)
        if isPerformingAction, action?.reportsInterruption == true { actionInterrupted = true }
        action?.cancel()
        _ = stopEngine()
        pairingPoll?.cancel()
        rotation?.cancel()
        librarySyncTask?.cancel()
        cancelLibraryRetry(clearPending: false)
    }

    func resume() async {
        let id = UUID()
        guard lifecycle.beginResume(id: id) else {
            if lifecycle.canRun, engineID == nil, rotation == nil { await restore() }
            return
        }
        await action?.wait()
        await drainingEngine?.value
        await pairingPoll?.value
        await rotation?.value
        guard lifecycle.finishResume(id: id, cancelled: Task.isCancelled) else { return }
        await restore()
        guard lifecycle.canRun, !Task.isCancelled, actionInterrupted else { return }
        actionInterrupted = false
        if actionError == nil {
            actionError = "A sync action was interrupted. Check its result before trying again."
        }
    }

    private func restorePairingAndKeyChange(_ coordinator: SyncAccountCoordinator) async {
        if rotation == nil, keyChange != .failed {
            switch accountStatus {
            case .active(let accountID, _) where rotationAccountID == accountID:
                keyChange = .failed
                rotationAccountID = nil
            case .active, .needsPairingAgain:
                keyChange = nil
                rotationAccountID = nil
            default:
                break
            }
        }
        let incoming = await coordinator.incomingPairing != nil
        guard lifecycle.canRun, !Task.isCancelled, rotation == nil else { return }
        if incoming || pairingOffer != nil || (pairingConfirmation != nil && !pairingWithoutResponse) {
            startPairingPoll(coordinator, incoming: incoming || pairingConfirmation != nil)
        }
    }

    func stop() {
        lifecycle = .stopped
        action?.cancel()
        pairingPoll?.cancel()
        rotation?.cancel()
        librarySyncTask?.cancel()
        cancelLibraryRetry(clearPending: true)
        _ = stopEngine()
        account = nil
        #if os(iOS)
        push?.pause()
        #endif
        clearPairing()
        assignRecoveryKey(nil)
    }

    func leave() async -> Bool {
        guard keyChange == nil else { return false }
        return await runAction(returning: false) {
            await self.leaveAccount()
        }
    }

    private func leaveAccount() async -> Bool {
        await stopEngine()?.value
        await pausePairingPoll()
        guard !Task.isCancelled else { return false }
        clearPairing()
        let files = FileManager.default
        do {
            #if os(iOS)
            await push?.drain()
            guard !Task.isCancelled else { return false }
            try push?.deactivateForLeave()
            if case .active = accountStatus, let coordinator = account?.coordinator {
                do throws(SyncAccountError) {
                    try await coordinator.clearPushRegistration()
                } catch .needsPairingAgain(let retirement) {
                    applyRetirement(retirement)
                } catch { push?.reportRegistrationClearFailure() }
            }
            #endif
            switch accountStatus {
            case .needsPairingAgain:
                break
            default:
                if let coordinator = account?.coordinator {
                    await coordinator.revokeOwnGrant()
                }
            }
            guard !Task.isCancelled else { return false }
            if !files.fileExists(atPath: leavingDirectory.path) {
                if files.fileExists(atPath: accountDirectory.path) {
                    try files.moveItem(at: accountDirectory, to: leavingDirectory)
                } else {
                    try SyncDisk.createDirectory(leavingDirectory)
                }
            }
            try await finishLeaving()
        } catch {
            actionError = "Yank couldn’t remove the server sync data from this \(deviceDescription). Try again."
            reportStatus(.failed(.state(.inputOutput)), message: actionError)
            return false
        }
        accountStatus = .empty
        status = .idle
        statusMessage = nil
        serverAddress = ""
        accountIDHex = nil
        deviceID = nil
        devices = []
        inboxTokens = []
        sharedLibraryStore.clearAll()
        librarySyncIssues = [:]
        cancelLibraryRetry(clearPending: true)
        lastSynced = nil
        store.markClipsWaiting([])
        assignRecoveryKey(nil)
        setupIssue = nil
        return true
    }

    private var accountDirectory: URL { directory.appendingPathComponent("Account", isDirectory: true) }
    private var leavingDirectory: URL { directory.appendingPathComponent("Leaving", isDirectory: true) }

    private func finishLeaving() async throws {
        let files = FileManager.default
        guard files.fileExists(atPath: leavingDirectory.path) else { return }
        account = nil
        if files.fileExists(atPath: accountDirectory.path) {
            try files.removeItem(at: accountDirectory)
        }
        try await vault.deleteAll()
        try await grants.deleteAll()
        try await deviceKeys.deleteAll()
        try await requestHeaders?.deleteAll()
        try files.removeItem(at: leavingDirectory)
    }

    func syncNow() {
        guard lifecycle.canRun, action == nil, rotation == nil, !rotationCancelInFlight else { return }
        if engineRun != nil {
            signalLocalChange()
            scheduleLibrarySync()
        } else {
            _ = startAction(returning: (), restoring: true) { await self.restoreAccount() }
        }
    }

    func retry() {
        syncNow()
    }

    func signalLocalChange() {
        guard lifecycle.canRun, let engine = engineRun?.engine else { return }
        engineSignalPending = true
        guard engineSignal == nil else { return }
        engineSignal = Task { [weak self] in
            guard let self else { return }
            defer { self.engineSignal = nil }
            while self.engineSignalPending, !Task.isCancelled {
                self.engineSignalPending = false
                if self.launcherObservationPending, let id = self.engineID {
                    self.launcherObservationPending = false
                    self.observeLauncher(id: id)
                }
                await engine.signalLocalChange()
            }
        }
    }

    func keepClipsLocal(_ ids: Set<UUID>) {
        guard let account, case .active = accountStatus, !isBusy, keyChange == nil else { return }
        do {
            try account.clips.keepOnThisDevice(ids)
            signalLocalChange()
        } catch {
            actionError = "Yank couldn’t keep those clips on this \(deviceDescription). Try again."
        }
    }

    func clearSetupIssue(for field: ServerSyncSetupIssue.Field) {
        if setupIssue?.field == field { setupIssue = nil }
    }

    func clearPairingMismatch() {
        pairingMismatch = false
    }

    func clearActionError() {
        actionError = nil
    }

    private func runAction<Result: Sendable>(returning fallback: Result, restoring: Bool = false,
                                             reportsInterruption: Bool = true,
                                             _ operation: @escaping @MainActor () async -> Result) async -> Result {
        guard let task = startAction(returning: fallback, restoring: restoring, reportsInterruption: reportsInterruption,
                                     operation) else { return fallback }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func startAction<Result: Sendable>(returning fallback: Result, restoring: Bool,
                                               reportsInterruption: Bool = true,
                                               _ operation: @escaping @MainActor () async -> Result) -> Task<Result, Never>? {
        guard lifecycle.canRun, action == nil, !Task.isCancelled else {
            if !restoring && !stopped {
                actionError = "Sync is resuming. Try again in a moment."
            }
            return nil
        }
        isPerformingAction = !restoring
        isRestoring = restoring
        if !restoring { actionError = nil }
        let task = Task {
            defer {
                self.action = nil
                self.isPerformingAction = false
                self.isRestoring = false
            }
            guard !Task.isCancelled else { return fallback }
            return await operation()
        }
        action = AccountAction(reportsInterruption: reportsInterruption, cancel: { task.cancel() },
                               wait: { _ = await task.value })
        return task
    }

    private func openAccount() throws -> AccountRuntime {
        if let account { return account }
        try SyncDisk.createDirectory(directory)
        var privateDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(attributes)
        let launcher = try makeLauncher(accountDirectory)
        let memory = try makeMemory?(accountDirectory)
        let metadata = accountDirectory.appendingPathComponent("Metadata", isDirectory: true)
        let clips = try ClipsAdapter(store: store, metadataDirectory: metadata)
        let preferences = try SettingsAdapter(store: settings,
                                              defaultHistoryLimit: SettingsDefaults.historyLimit,
                                              defaultRetentionMinutes: SettingsDefaults.retentionMinutes,
                                              metadataDirectory: metadata)
        let snippets = try LauncherCollectionAdapter(.snippets, store: launcher, metadataDirectory: metadata)
        let quicklinks = try LauncherCollectionAdapter(.quicklinks, store: launcher, metadataDirectory: metadata)
        var adapters: [any SyncCollectionAdapter] = [clips, preferences, snippets, quicklinks]
        if let memory {
            adapters.append(try MemoryCollectionAdapter(store: memory, metadataDirectory: metadata))
        }
        let sharedLibraries = try SharedLibrariesAdapter(store: sharedLibraryStore, metadataDirectory: metadata)
        let coordinator = try SyncAccountCoordinator(
            directory: accountDirectory, sync: YankSync(primitives: AppleSyncPrimitives()), vault: vault,
            adapters: adapters + [sharedLibraries], inboxClips: InboxClipMaker(),
            deviceKeys: deviceKeys, grants: grants, requestHeaders: requestHeaders
        )
        let runtime = AccountRuntime(coordinator: coordinator, clips: clips, launcher: launcher, memory: memory,
                                     reporting: ServerSyncReporting(store: store, clips: clips))
        account = runtime
        return runtime
    }

    private func refreshAccount(_ coordinator: SyncAccountCoordinator, preserveIncomingPairing: Bool = false)
        async throws(SyncAccountError) {
        guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
        let accountStatus = try await coordinator.status()
        guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
        let address = try await coordinator.serverAddress()
        guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
        self.accountStatus = accountStatus
        if let address {
            serverAddress = address.text
        }
        deviceID = coordinator.deviceID
        accountIDHex = await coordinator.accountIDHex()
        switch accountStatus {
        case .active:
            try await refreshDevices(coordinator)
            let key = try await coordinator.recoveryKeyToConfirm()
            let fromKeyChange = await coordinator.showsKeyChangeRecoveryNotice()
            guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
            assignRecoveryKey(key, fromKeyChange: fromKeyChange)
        case .needsPairingAgain(let retirement):
            applyRetirement(retirement, preserveIncomingPairing: preserveIncomingPairing)
        default:
            assignRecoveryKey(nil)
            devices = []
        }
    }

    private func refreshDevices(_ coordinator: SyncAccountCoordinator) async throws(SyncAccountError) {
        guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
        let next = try await coordinator.listDevices()
        guard lifecycle.canRun, !Task.isCancelled else { throw .cancelled }
        guard case .active = accountStatus, next != devices else { return }
        devices = next
    }

    private func startEngine(_ coordinator: SyncAccountCoordinator) async throws(SyncAccountError) {
        guard !stopped, !suspended, !Task.isCancelled, engineID == nil,
              case .active(let accountID, _) = accountStatus else { return }
        let id = UUID()
        engineID = id
        if let drainingEngine {
            await drainingEngine.value
            guard !stopped, !suspended, !Task.isCancelled, engineID == id else {
                if engineID == id { engineID = nil }
                return
            }
        }
        reportStatus(.syncing)
        let (stream, continuation) = AsyncStream.makeStream(of: SyncEngineEvent.self)
        let engine: SyncEngine
        do {
            #if os(iOS)
            if let push, !push.isAvailable { try await push.clearUnconfiguredDevice(coordinator) }
            #endif
            engine = try await coordinator.makeEngine { event in continuation.yield(event) }
        } catch {
            if engineID == id { engineID = nil }
            continuation.finish()
            throw error
        }
        guard !stopped, !suspended, !Task.isCancelled, engineID == id else {
            if engineID == id { engineID = nil }
            continuation.finish()
            return
        }
        let run = Task {
            defer { continuation.finish() }
            do throws(SyncEngineError) {
                try await engine.run()
            } catch {
                if !Task.isCancelled {
                    continuation.yield(.status(.failure(error)))
                }
            }
        }
        let events = Task { [weak self] in
            for await event in stream {
                guard let self, self.engineID == id else { return }
                await self.handleEngineEvent(event, id: id, coordinator: coordinator)
            }
            if let self, self.engineID == id { _ = self.stopEngine() }
        }
        engineRun = EngineRun(engine: engine, run: run, events: events)
        observeLocalChanges(id: id)
        #if os(iOS)
        if let push, push.isAvailable {
            push.activate(coordinator, accountID: accountID) { [weak self] in self?.signalLocalChange() }
        }
        #endif
    }

    private func stopEngine() -> Task<Void, Never>? {
        engineID = nil
        engineSignalPending = false
        launcherObservationPending = false
        engineSignal?.cancel()
        observerTokens.forEach { NotificationCenter.default.removeObserver($0) }
        observerTokens = []
        let run = engineRun
        engineRun = nil
        if let run {
            run.events.cancel()
            run.run.cancel()
            let signal = engineSignal
            drainingEngine = Task { [weak self] in
                await run.run.value
                await run.events.value
                await signal?.value
                self?.drainingEngine = nil
            }
        }
        return drainingEngine
    }

    private func observeLocalChanges(id: UUID) {
        var notifications: [(Notification.Name, AnyObject?)] = [
            (.yankLocalStoreDidChange, store), (.yankClipSourcesChanged, store),
            (.yankSyncedSettingsChanged, nil), (.yankSharedLibrariesChanged, sharedLibraryStore)
        ]
        if let memory = account?.memory {
            notifications.append((.yankMemoryLibraryChanged, memory))
        }
        observerTokens = notifications.map { name, object in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.engineID == id else { return }
                    self.signalLocalChange()
                }
            }
        }
        observeLauncher(id: id)
    }

    private func observeLauncher(id: UUID) {
        guard let launcher = account?.launcher else { return }
        withObservationTracking {
            _ = launcher.libraryForSync
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.engineID == id else { return }
                self.launcherObservationPending = true
                self.signalLocalChange()
            }
        }
    }

    private func handleEngineEvent(_ event: SyncEngineEvent, id: UUID,
                                   coordinator: SyncAccountCoordinator) async {
        switch event {
        case .status(.needsPairingAgain(let retirement)):
            applyRetirement(retirement)
        case .status(let status):
            reportStatus(status)
        case .passCompleted(let result):
            if result.inboxArrivals > 0 {
                inboxArrivalPulse &+= 1
                #if os(macOS)
                arrivalHUD.show(.init(message: "Arrived"), on: nil)
                #endif
            }
            if result.librariesChanged { scheduleLibrarySync() }
            if let date = account?.reporting.completed(result) { lastSynced = date }
            if !result.issues.isEmpty, result.retirement == nil, !result.frozen {
                let hasSizeLimit = result.issues.contains {
                    switch $0.error {
                    case .fileTooLarge, .recordTooLarge, .http(.tooLarge): true
                    default: false
                    }
                }
                statusMessage = hasSizeLimit
                    ? "An item couldn’t sync because it exceeds your server’s size limit."
                    : "Some records could not sync. Yank will try again."
            }
            if await collectKeys(coordinator, id: id) { return }
            do {
                let next = try await coordinator.approvedDevices()
                guard engineID == id else { return }
                if devices != next { devices = next }
                #if os(macOS)
                if result.shouldWakePhones, !isBusy, keyChange == nil,
                   devices.contains(where: { $0.platform.value == .iOS && $0.pushHandle.value != nil }) {
                    do {
                        for wake in try await coordinator.wakePhones() {
                            if case .failed(let error) = wake.outcome {
                                Log.app.warning("Could not request a phone sync wake: \(error.description, privacy: .public)")
                            }
                        }
                    } catch .needsPairingAgain(let retirement) {
                        if engineID == id { applyRetirement(retirement) }
                    } catch .busy, .cancelled {
                        break
                    } catch {
                        Log.app.warning("Could not request a phone sync wake.")
                    }
                }
                #endif
            } catch {
                guard engineID == id else { return }
                reportAccountFailure(error)
            }
        case .recordError(let issue):
            if case .record(.inboxNeedsAnotherDevice) = issue.error {
                statusMessage = SyncCopy.inboxNeedsAnotherDevice
            } else {
                Log.app.warning("Sync item issue for \(issue.id.collection.rawValue, privacy: .public)/\(Wire.hex(issue.id.id), privacy: .public): \(String(describing: issue.error), privacy: .public)")
            }
        }
    }

    /// Collects a new account key that another device made for this one, at most once a minute. When the key
    /// changed the engine restarts, so it seals and opens with the new key. Returns true in that case.
    private func collectKeys(_ coordinator: SyncAccountCoordinator, id: UUID) async -> Bool {
        guard Date().timeIntervalSince(lastKeyCheck) >= Self.keyCheckInterval else { return false }
        lastKeyCheck = Date()
        do throws(SyncAccountError) {
            guard try await coordinator.collectKeyRotation(), engineID == id else { return false }
        } catch .needsPairingAgain(let retirement) {
            if engineID == id { applyRetirement(retirement) }
            return false
        } catch .busy, .accountOperationPending, .cancelled {
            return false
        } catch {
            Log.app.warning("Could not check for a new account key.")
            return false
        }
        Task { [self] in await restartEngine(coordinator) }
        return true
    }

    private func restartEngine(_ coordinator: SyncAccountCoordinator) async {
        await stopEngine()?.value
        do throws(SyncAccountError) {
            try await refreshAccount(coordinator)
            try await startEngine(coordinator)
        } catch {
            if lifecycle.canRun, !Task.isCancelled { reportAccountFailure(error) }
        }
    }

    private func reportStatus(_ next: SyncEngineStatus, message: String? = nil) {
        status = next
        statusMessage = message
        switch next {
        case .syncing:
            account?.reporting.started()
        case .waitingForNetwork:
            statusMessage = "Waiting for the network"
            account?.reporting.failed("Can’t reach the server")
        case .frozen:
            statusMessage = "Paused while another device changes the key"
        case .failed(let error):
            let reason = message ?? ServerSyncSession.failureMessage(error)
            statusMessage = reason
            if let account { account.reporting.failed(reason) }
            else { store.markSyncFailed(reason) }
        case .needsPairingAgain:
            statusMessage = YankSyncPresentation.removed
        case .idle, .waiting:
            break
        }
    }

    private func applyRetirement(_ retirement: SyncAccountRetirement, preserveIncomingPairing: Bool = false) {
        guard !stopped else { return }
        #if os(iOS)
        push?.deactivate()
        #endif
        if !preserveIncomingPairing {
            pairingPoll?.cancel()
            clearPairing()
        }
        accountStatus = .needsPairingAgain(retirement)
        reportStatus(.needsPairingAgain(retirement))
        account?.reporting.failed("Pair this device again to reconnect to your sync server.")
        if !preserveIncomingPairing { account = nil }
        devices = []
        assignRecoveryKey(nil)
        store.markSyncedSettingsRead()
        librarySyncTask?.cancel()
        cancelLibraryRetry(clearPending: true)
        _ = stopEngine()
    }

    private func reportAccountFailure(_ error: SyncAccountError) {
        switch error {
        case .cancelled, .http(.cancelled), .engine(.cancelled), .engine(.http(.cancelled)):
            return
        case .http(let failure):
            reportStatus(.failure(.http(failure)))
        case .engine(let failure):
            reportStatus(.failure(failure))
        case .missingSeed:
            reportStatus(.failed(.state(.inputOutput)), message: "Yank can’t open the saved account key.")
        default:
            reportStatus(.failed(.state(.inputOutput)), message: "Yank couldn’t open your server sync account. Try again.")
        }
    }
}

extension ServerSyncController {
    func loadRequestHeaders(for address: SyncServerAddress) async throws(SyncError) -> [SyncRequestHeader] {
        guard let requestHeaders else { throw .inputOutput }
        return try await requestHeaders.load(for: address)
    }

    func saveRequestHeaders(_ headers: [SyncRequestHeader], for address: SyncServerAddress) async -> Bool {
        await runAction(returning: false, reportsInterruption: false) {
            do {
                guard let requestHeaders = self.requestHeaders else { return false }
                try await requestHeaders.save(headers, for: address)
                self.clearSetupIssue(for: .address)
                return true
            } catch {
                return false
            }
        }
    }

    func createAccount(address: String, enrollmentToken: String) async {
        await connect(address: address, field: .token) { coordinator, address in
            _ = try await coordinator.setUp(address: address, enrollmentToken: enrollmentToken,
                                            profile: try self.deviceProfile())
        }
    }

    /// One link from the server owner replaces the address, enrolment token, web client address and headers.
    func connect(invite: SyncInviteLink) async {
        if !invite.headers.isEmpty {
            guard await saveRequestHeaders(invite.headers, for: invite.address) else {
                actionError = "Yank couldn’t save this server’s settings. Try again."
                return
            }
        }
        if let web = invite.webClientAddress, setWebClientAddress(web) != nil {
            Log.app.warning("Could not use the web client address from the invite.")
        }
        await createAccount(address: invite.address.text, enrollmentToken: invite.token)
    }

    func joinWithRecoveryKey(address: String, key: String) async {
        await connect(address: address, field: .recoveryKey) { coordinator, address in
            _ = try await coordinator.recover(address: address, recoveryKey: key,
                                              profile: try self.deviceProfile())
        }
    }

    func joinWithCode(address: String, code: String) async {
        await connect(address: address, field: .pairingCode) { coordinator, address in
            let progress: SyncNewPairingProgress
            let profile = try self.deviceProfile()
            do {
                do {
                    progress = try await coordinator.startPairing(address: address, code: code, profile: profile)
                } catch SyncAccountError.pairingAlreadyStarted {
                    guard !Task.isCancelled else { return }
                    try await coordinator.cancelPairing()
                    progress = try await coordinator.startPairing(address: address, code: code, profile: profile)
                } catch { throw error }
            } catch SyncAccountError.pairingAlreadyUsed {
                guard !Task.isCancelled else { return }
                let now = UInt64(Date().timeIntervalSince1970)
                let request = try YankSync(primitives: AppleSyncPrimitives())
                    .makePairingRequest(code: code, address: address, now: now)
                self.pairingWithoutResponse = true
                self.pairingConfirmation = .init(text: request.confirmation, expires: request.expires)
                return
            } catch { throw error }
            try await self.advanceIncomingPairing(progress, coordinator: coordinator)
            if !self.pairingWithoutResponse, await self.isWaitingForHost(coordinator) {
                self.startPairingPoll(coordinator, incoming: true)
            }
        }
    }

    func cancelSetup() async -> Bool {
        guard case .settingUp = accountStatus, let coordinator = account?.coordinator,
              keyChange == nil else { return false }
        return await runAction(returning: false) { [self] in
            do {
                try await coordinator.cancelSetup()
                try await refreshAccount(coordinator)
                setupIssue = nil
                return true
            } catch {
                actionError = "Yank couldn’t leave this unfinished setup. Try creating the account again."
                return false
            }
        }
    }

    @discardableResult
    func confirmRecoveryKey() async -> Bool {
        guard let accountID = recoveryKey?.accountID, let coordinator = account?.coordinator else { return false }
        return await runAction(returning: false, reportsInterruption: false) { [self] in
            guard lifecycle.canRun, !Task.isCancelled else { return false }
            do throws(SyncAccountError) {
                try await coordinator.confirmRecoveryKey(for: accountID)
            } catch {
                if lifecycle.canRun, !Task.isCancelled {
                    actionError = "Yank couldn’t save your confirmation. Try again."
                }
                return false
            }
            assignRecoveryKey(nil)
            do throws(SyncAccountError) {
                try await refreshAccount(coordinator)
                try await startEngine(coordinator)
            } catch {
                if lifecycle.canRun, !Task.isCancelled { reportAccountFailure(error) }
            }
            return true
        }
    }

    /// Whether this device has asked to join and the other device has not finished approving it yet.
    private func isWaitingForHost(_ coordinator: SyncAccountCoordinator) async -> Bool {
        if pairingConfirmation != nil || pairingCheck != nil { return true }
        return await coordinator.incomingPairing != nil
    }

    /// Removes one device and changes the account key. Returns the names of devices that must pair again, or nil
    /// when it failed. The new recovery key is then in `recoveryKey` until the person confirms it.
    @discardableResult
    func removeDevice(_ id: String) async -> [String]? {
        guard let coordinator = account?.coordinator, case .active = accountStatus, keyChange == nil else { return nil }
        let removed = await runAction(returning: nil, reportsInterruption: false) { [self] () async -> [String]? in
            guard lifecycle.canRun, !Task.isCancelled else { return nil }
            await stopEngine()?.value
            var mustPairAgain: [String]?
            do throws(SyncAccountError) {
                let result = try await coordinator.removeDevice(id: id)
                assignRecoveryKey(result.recoveryKey, fromKeyChange: true)
                mustPairAgain = result.devicesToPairAgain
            } catch {
                if lifecycle.canRun, !Task.isCancelled { actionError = Self.deviceFailureMessage(error, whenRemoving: true) }
            }
            await restartAfterKeyChange(coordinator)
            return mustPairAgain
        }
        if removed != nil { await refreshServerDevices() }
        return removed
    }

    /// Moves an account whose recovery key is its account key to a separate recovery key, without removing a
    /// device. Returns the names of devices that must pair again, or nil when it failed. The new recovery key is
    /// then in `recoveryKey` until the person confirms it.
    @discardableResult
    func changeRecoveryKey() async -> [String]? {
        guard let coordinator = account?.coordinator, case .active = accountStatus, keyChange == nil,
              recoveryKey == nil else { return nil }
        let changed = await runAction(returning: nil, reportsInterruption: false) { [self] () async -> [String]? in
            guard lifecycle.canRun, !Task.isCancelled else { return nil }
            await stopEngine()?.value
            var mustPairAgain: [String]?
            do throws(SyncAccountError) {
                let result = try await coordinator.changeRecoveryKey()
                assignRecoveryKey(result.recoveryKey, fromKeyChange: true)
                mustPairAgain = result.devicesToPairAgain
            } catch {
                if lifecycle.canRun, !Task.isCancelled { actionError = Self.recoveryKeyFailureMessage(error) }
            }
            await restartAfterKeyChange(coordinator)
            return mustPairAgain
        }
        if changed != nil { await refreshServerDevices() }
        return changed
    }

    private func restartAfterKeyChange(_ coordinator: SyncAccountCoordinator) async {
        do throws(SyncAccountError) {
            try await refreshAccount(coordinator)
            try await startEngine(coordinator)
        } catch {
            if lifecycle.canRun, !Task.isCancelled { reportAccountFailure(error) }
        }
    }

    /// Makes a new recovery key for this account without changing the account key; the old recovery key stops
    /// working. Returns whether it worked. The new key is then in `recoveryKey` until the person confirms it.
    @discardableResult
    func makeNewRecoveryKey() async -> Bool {
        guard let coordinator = account?.coordinator, case .active = accountStatus, keyChange == nil,
              recoveryKey == nil else { return false }
        return await runAction(returning: false, reportsInterruption: false) { [self] in
            guard lifecycle.canRun, !Task.isCancelled else { return false }
            do throws(SyncAccountError) {
                let key = try await coordinator.makeNewRecoveryKey()
                assignRecoveryKey(key)
            } catch {
                if lifecycle.canRun, !Task.isCancelled { actionError = Self.recoveryKeyFailureMessage(error) }
                return false
            }
            await refreshServerDevices()
            return true
        }
    }

    private static func recoveryKeyFailureMessage(_ error: SyncAccountError) -> String {
        switch error {
        case .keyRotationUnsupported:
            "This server can’t make a new recovery key."
        case .keyChainFull:
            "This account’s key has changed too many times. Change the account key instead."
        case .http(.network), .http(.unreachable):
            "Can’t reach this server. Check the connection."
        default:
            "Yank couldn’t make a new recovery key. Try again."
        }
    }

    private func connect(address value: String, field: ServerSyncSetupIssue.Field,
                         operation: @escaping @MainActor (SyncAccountCoordinator, SyncServerAddress) async throws -> Void) async {
        await runAction(returning: ()) { [self] in
            setupIssue = nil
            let address: SyncServerAddress
            do throws(ServerSyncSetupIssue) {
                address = try ServerSyncSetupIssue.parseAddress(value)
            } catch {
                setupIssue = error
                return
            }
            do {
                try await finishLeaving()
                let coordinator = try openAccount().coordinator
                guard !Task.isCancelled else { return }
                if field == .token, case .empty = accountStatus {
                    do throws(SyncHTTPError) {
                        let server = await coordinator.client(at: address)
                        _ = try await server.info()
                    } catch {
                        guard !stopped, !Task.isCancelled else { return }
                        setupIssue = error == .network ? .offline : .unreachable
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                try await operation(coordinator, address)
                guard !stopped, !Task.isCancelled else { return }
                if field == .pairingCode, await isWaitingForHost(coordinator) {
                    serverAddress = address.text
                    return
                }
                try await refreshAccount(coordinator)
                try await startEngine(coordinator)
            } catch {
                guard !stopped, !Task.isCancelled else { return }
                let failure = SyncAccountError.wrap(error)
                if let coordinator = account?.coordinator {
                    await refreshAfterAccountFailure(coordinator)
                }
                guard !Task.isCancelled else { return }
                if field == .pairingCode, pairingConfirmation == nil, !Self.isRetryable(failure),
                   let coordinator = account?.coordinator {
                    await discardPairingDraft(coordinator)
                }
                reportSetupFailure(failure, field: field)
            }
        }
    }

    private func refreshAfterAccountFailure(_ coordinator: SyncAccountCoordinator) async {
        do {
            try await refreshAccount(coordinator)
        } catch {
            reportAccountFailure(error)
        }
    }

    private func reportSetupFailure(_ failure: SyncAccountError, field: ServerSyncSetupIssue.Field) {
        switch failure {
        case .http(.network), .engine(.http(.network)):
            setupIssue = .offline
        case .http(.unreachable), .http(.redirect), .http(.invalidResponse), .http(.notFound),
             .http(.internalServer), .http(.badGateway), .engine(.http(.unreachable)),
             .engine(.http(.internalServer)), .engine(.http(.badGateway)):
            setupIssue = .unreachable
        case .invalidRecoveryKey:
            setupIssue = .init(field: .recoveryKey, message: "That recovery key has a mistyped character.")
        case .noAccountForRecoveryKey:
            setupIssue = .init(field: .recoveryKey, message: "No account found for this key on this server.")
        case .http(.unauthorized) where field == .token,
             .http(.forbidden) where field == .token,
             .http(.badRequest) where field == .token,
             .http(.invalidRequest) where field == .token,
             .enrollmentRequired where field == .token:
            setupIssue = .init(field: .token, message: "That enrolment token was not accepted.")
        case .crypto(.invalidCode), .crypto(.invalidCodeLength), .crypto(.invalidCheckCharacters), .crypto(.wrongCode):
            setupIssue = .init(field: field, message: "That pairing code has a mistyped character.")
        case .pairingExpired, .pairingAlreadyUsed, .pairingAbandoned:
            setupIssue = .init(field: .pairingCode, message: "That pairing code has expired. Ask for a new code.")
        case .accountOperationPending:
            actionError = "Finish the pending server sync setup before starting another."
        case .cancelled, .http(.cancelled):
            break
        default:
            actionError = "Yank couldn’t connect to this account. Try again."
        }
    }
}

extension ServerSyncController {
    /// On a server with pairing 2 the code comes with a link, the other device asks to join, and both show the same digits.
    func startAddingDevice() async {
        guard let coordinator = account?.coordinator, case .active = accountStatus,
              keyChange == nil else { return }
        await runAction(returning: ()) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do throws(SyncAccountError) {
                if pairingOffer != nil || pairingMatchesDigits {
                    try await coordinator.cancelPairing()
                }
                clearPairing()
                guard !Task.isCancelled else { return }
                let matchesDigits = try await coordinator.serverSupports(Self.pairingDigitsFeature)
                let offer = try await coordinator.startAddingDevice(pairing2: matchesDigits)
                if !stopped {
                    pairingOffer = offer
                    pairingMatchesDigits = matchesDigits
                    if matchesDigits { startPairingPoll(coordinator, incoming: false) }
                }
            } catch {
                await reportPairingFailure(error, incoming: false, coordinator: coordinator)
            }
        }
    }

    /// Pairing 2: this device scanned the code another device shows, so it waits for that device to ask.
    func startApprovingScannedDevice(_ link: SyncPairingLink) async {
        guard let coordinator = account?.coordinator, case .active = accountStatus, keyChange == nil else { return }
        await runAction(returning: ()) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do throws(SyncAccountError) {
                if pairingOffer != nil || pairingMatchesDigits {
                    try await coordinator.cancelPairing()
                }
                clearPairing()
                try await coordinator.startApprovingScannedDevice(link)
                guard !stopped else { return }
                pairingMatchesDigits = true
                startPairingPoll(coordinator, incoming: false)
            } catch {
                await reportPairingFailure(error, incoming: false, coordinator: coordinator)
            }
        }
    }

    /// Pairing 2: the person picked the device to add. Its six digits appear in `pairingCheck`.
    func acceptPairingCandidate(_ candidate: SyncPairingCandidate) async {
        guard let coordinator = account?.coordinator, pairingMatchesDigits, !pairingApproved else { return }
        await runAction(returning: ()) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do throws(SyncAccountError) {
                let check = try await coordinator.acceptPairingRequest(candidate.id)
                guard !stopped else { return }
                pairingCheck = check
                pairingChosen = candidate
                pairingCandidates = []
                startPairingPoll(coordinator, incoming: false)
            } catch {
                if Self.isRetryable(error) { startPairingPoll(coordinator, incoming: false) }
                await reportPairingFailure(error, incoming: false, coordinator: coordinator)
            }
        }
    }

    /// Pairing 2: the person saw the same digits on both devices.
    func confirmPairingCheck() async {
        guard let coordinator = account?.coordinator, pairingCheck != nil, !pairingApproved else { return }
        await runAction(returning: ()) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do throws(SyncAccountError) {
                let progress = try await coordinator.confirmPairingCheck()
                try await advanceOutgoingPairing(progress, coordinator: coordinator)
                if pairingMatchesDigits { startPairingPoll(coordinator, incoming: false) }
            } catch {
                if Self.isRetryable(error) { startPairingPoll(coordinator, incoming: false) }
                await reportPairingFailure(error, incoming: false, coordinator: coordinator)
            }
        }
    }

    func confirmAddingDevice(_ confirmation: String) async {
        guard let offer = pairingOffer, let coordinator = account?.coordinator,
              !pairingApproved, Date().timeIntervalSince1970 < Double(offer.expires) else { return }
        await runAction(returning: ()) { [self] in
            pairingMismatch = false
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do throws(SyncAccountError) {
                let progress = try await coordinator.confirmAddingDevice(confirmation)
                try await advanceOutgoingPairing(progress, coordinator: coordinator)
                if pairingOffer != nil { startPairingPoll(coordinator, incoming: false) }
            } catch {
                if Self.isRetryable(error) {
                    startPairingPoll(coordinator, incoming: false)
                }
                await reportPairingFailure(error, incoming: false, coordinator: coordinator)
            }
        }
    }

    func cancelPairing() async {
        guard let coordinator = account?.coordinator else { return }
        await runAction(returning: ()) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return }
            do {
                try await coordinator.cancelPairing()
                clearPairing()
                try await refreshAccount(coordinator)
                try await startEngine(coordinator)
            } catch SyncAccountError.accountOperationPending {
                startPairingPoll(coordinator, incoming: true)
            } catch {
                actionError = "Yank couldn’t stop this pairing. Try again."
            }
        }
    }

    private func startPairingPoll(_ coordinator: SyncAccountCoordinator, incoming: Bool) {
        guard !stopped, !suspended, pairingPoll == nil else { return }
        pairingPoll = Task { [weak self] in
            let minimum: UInt64 = 2
            var delay: Duration = .seconds(Int64(minimum))
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) }
                catch { break }
                guard let self, !self.stopped else { break }
                do {
                    if incoming {
                        let progress = try await coordinator.pollPairing()
                        if Task.isCancelled {
                            if case .confirmation(let confirmation) = progress, !self.stopped {
                                self.pairingConfirmation = confirmation
                            }
                            break
                        }
                        try await self.advanceIncomingPairing(progress, coordinator: coordinator)
                        if case .paired = progress { break }
                    } else {
                        let progress = try await coordinator.pollAddingDevice()
                        guard !Task.isCancelled else { break }
                        if self.pairingMatchesDigits, self.pairingChosen == nil {
                            self.pairingCandidates = try await coordinator.pendingPairingRequests()
                        }
                        try await self.advanceOutgoingPairing(progress, coordinator: coordinator)
                        if case .paired = progress { break }
                    }
                    delay = .seconds(Int64(minimum))
                } catch {
                    guard !Task.isCancelled else { break }
                    let failure = SyncAccountError.wrap(error)
                    if Self.isRetryable(failure) {
                        delay = Self.retryDelay(failure, minimum: minimum)
                    } else {
                        await self.reportPairingFailure(failure, incoming: incoming, coordinator: coordinator)
                        break
                    }
                }
            }
            self?.pairingPoll = nil
        }
    }

    private func pausePairingPoll() async {
        guard let poll = pairingPoll else { return }
        poll.cancel()
        await poll.value
    }

    private func clearPairing() {
        pairingWithoutResponse = false
        pairingOffer = nil
        pairingConfirmation = nil
        pairingCheck = nil
        pairingMismatch = false
        pairingApproved = false
        pairingCandidates = []
        pairingChosen = nil
        pairingMatchesDigits = false
    }

    private func advanceIncomingPairing(_ progress: SyncNewPairingProgress,
                                        coordinator: SyncAccountCoordinator) async throws(SyncAccountError) {
        guard !stopped else { return }
        switch progress {
        case .confirmation(let confirmation):
            pairingConfirmation = confirmation
        case .check(let check):
            pairingCheck = check
        case .waitingForResponse:
            break
        case .paired:
            clearPairing()
            try await refreshAccount(coordinator)
            try await startEngine(coordinator)
        }
    }

    private func advanceOutgoingPairing(_ progress: SyncExistingPairingProgress,
                                        coordinator: SyncAccountCoordinator) async throws(SyncAccountError) {
        guard !stopped else { return }
        switch progress {
        case .waitingForRequests, .waitingForConfirmation:
            break
        case .waitingForDevice:
            pairingApproved = true
        case .paired:
            clearPairing()
            try await refreshDevices(coordinator)
            signalLocalChange()
        }
    }

    private func discardPairingDraft(_ coordinator: SyncAccountCoordinator) async {
        do {
            try await coordinator.cancelPairing()
        } catch SyncAccountError.accountOperationPending {
            actionError = "Yank will resume the verified pairing when you try again."
        } catch {
            actionError = "Yank couldn’t clear the interrupted pairing. Try again."
        }
    }

    private func reportPairingFailure(_ error: SyncAccountError, incoming: Bool,
                                      coordinator: SyncAccountCoordinator) async {
        guard !stopped, !Task.isCancelled else { return }
        switch error {
        case .cancelled, .http(.cancelled), .busy:
            break
        case .crypto(.wrongConfirmation), .crypto(.wrongCode), .crypto(.invalidCode),
             .crypto(.invalidCodeLength), .crypto(.invalidCheckCharacters), .crypto(.ambiguousConfirmation):
            if incoming { reportSetupFailure(error, field: .pairingCode) }
            else { pairingMismatch = true }
        case .pairingExpired, .crypto(.expired):
            pairingApproved = false
            if incoming && pairingConfirmation == nil {
                reportSetupFailure(.pairingExpired, field: .pairingCode)
            } else if !incoming && pairingMatchesDigits {
                await discardPairingDraft(coordinator)
                clearPairing()
                if actionError == nil { actionError = "That code has expired. Try again with a new code." }
            }
        case .crypto(.responseMismatch) where incoming && pairingConfirmation != nil:
            break
        case .needsPairingAgain(let retirement):
            clearPairing()
            applyRetirement(retirement)
        case .http(.network), .http(.unreachable):
            actionError = "Can’t reach this server. Check the connection."
        case .http(.rateLimited):
            actionError = "The server is busy. Yank will try again."
        default:
            if incoming {
                clearPairing()
                await refreshAfterAccountFailure(coordinator)
            }
            actionError = "Yank couldn’t finish pairing. Try again."
        }
    }

    private static func isRetryable(_ error: SyncAccountError) -> Bool {
        switch error {
        case .busy, .http(.network), .http(.unreachable), .http(.rateLimited), .http(.internalServer), .http(.badGateway),
             .engine(.http(.network)), .engine(.http(.unreachable)), .engine(.http(.rateLimited)), .engine(.http(.internalServer)),
             .engine(.http(.badGateway)):
            true
        default:
            false
        }
    }
}

extension ServerSyncController {
    @discardableResult
    func changeKey() async -> Bool {
        guard case .active(let accountID, false) = accountStatus, let coordinator = account?.coordinator,
              keyChange == nil else { return false }
        return await runAction(returning: false) { [self] in
            await pausePairingPoll()
            guard !Task.isCancelled else { return false }
            do {
                try await coordinator.cancelPairing()
                clearPairing()
                return scheduleRotation(coordinator, accountID: accountID)
            } catch {
                guard !stopped, !Task.isCancelled else { return false }
                keyChange = .failed
                return true
            }
        }
    }

    func dismissKeyChangeFailure() {
        if keyChange == .failed { keyChange = nil }
    }

    func cancelKeyChange() async {
        guard let coordinator = account?.coordinator, case .progress = keyChange,
              let accountID = rotationAccountID, !rotationCancelInFlight else { return }
        await runAction(returning: ()) { [self] in
            rotationCancelInFlight = true
            rotationCancellationRequested = true
            defer { rotationCancelInFlight = false }
            do throws(SyncAccountError) {
                try await coordinator.cancelKeyChange(for: accountID)
                let task = rotation
                task?.cancel()
                await task?.value
                guard !stopped else { return }
                keyChange = nil
                rotationAccountID = nil
                actionError = nil
                guard !Task.isCancelled else { return }
                try await refreshAccount(coordinator)
                try await startEngine(coordinator)
            } catch {
                rotationCancellationRequested = false
                guard !stopped, !Task.isCancelled else { return }
                if error == .accountOperationPending {
                    keyChange = .finishing
                } else {
                    actionError = "Yank couldn’t cancel the key change. Try again."
                }
            }
        }
    }

    private func scheduleRotation(_ coordinator: SyncAccountCoordinator, accountID: Data,
                                  stage: SyncKeyChangeStage = .prepared) -> Bool {
        guard rotation == nil, lifecycle.canRun, !Task.isCancelled else { return false }
        #if os(iOS)
        push?.deactivate()
        #endif
        rotationAccountID = accountID
        rotationCancellationRequested = false
        switch stage {
        case .moved, .awaitingRecoveryConfirmation, .lost, .snapshotUploaded:
            keyChange = .finishing
        case .successorCreated, .snapshotSaved:
            updateKeyChange(.uploading)
        case .abandoning:
            keyChange = .cancelling
        case .prepared, .frozen:
            updateKeyChange(.preparing)
        }
        rotation = Task { [weak self] in
            guard let self else { return }
            defer { self.rotation = nil }
            guard !Task.isCancelled else { return }
            await self.stopEngine()?.value
            guard self.lifecycle.canRun, !Task.isCancelled else { return }
            #if os(iOS)
            await self.push?.drain()
            guard self.lifecycle.canRun, !Task.isCancelled else { return }
            if case .active = self.accountStatus {
                do throws(SyncAccountError) {
                    try await coordinator.clearPushRegistration()
                } catch .needsPairingAgain(let retirement) {
                    self.applyRetirement(retirement)
                    self.keyChange = nil
                    self.rotationAccountID = nil
                    return
                } catch { self.push?.reportRegistrationClearFailure() }
            }
            #endif
            if stage == .snapshotUploaded {
                do throws(SyncAccountError) {
                    let canCancel = try await coordinator.canCancelKeyChange(for: accountID)
                    guard self.lifecycle.canRun, !Task.isCancelled else { return }
                    self.updateKeyChange(canCancel ? .uploading : .finishing)
                } catch {
                    guard self.lifecycle.canRun, !Task.isCancelled else { return }
                    self.reportAccountFailure(error)
                }
            }
            await self.runRotation(coordinator, accountID: accountID)
        }
        return true
    }

    private func runRotation(_ coordinator: SyncAccountCoordinator, accountID: Data) async {
        while lifecycle.canRun, !Task.isCancelled, !rotationCancellationRequested {
            do {
                let result = try await coordinator.changeAccountKey(for: accountID) { [weak self] update in
                    await self?.updateKeyChange(update)
                }
                guard lifecycle.canRun, !Task.isCancelled else { return }
                switch result {
                case .pending:
                    continue
                case .recoveryKey(let key):
                    assignRecoveryKey(key, fromKeyChange: true)
                    await restartAfterRotation(coordinator)
                    guard lifecycle.canRun, !Task.isCancelled else { return }
                case .pairAgain(let retirement):
                    applyRetirement(retirement)
                }
                keyChange = nil
                rotationAccountID = nil
                actionError = nil
                return
            } catch {
                guard !stopped, !Task.isCancelled, !rotationCancellationRequested else { return }
                if await finishInterruptedRotation(coordinator, accountID: accountID, failure: error) { return }
                do { try await Task.sleep(for: Self.retryDelay(error, minimum: Self.rotationRetryMinimum)) }
                catch { return }
            }
        }
    }

    private func finishInterruptedRotation(_ coordinator: SyncAccountCoordinator, accountID: Data,
                                           failure: SyncAccountError) async -> Bool {
        do {
            let canCancel = try await coordinator.canCancelKeyChange(for: accountID)
            guard lifecycle.canRun, !Task.isCancelled, !rotationCancellationRequested else { return true }
            if canCancel {
                try await coordinator.cancelKeyChange(for: accountID)
                guard lifecycle.canRun, !Task.isCancelled, !rotationCancellationRequested else { return true }
                await restartAfterRotation(coordinator)
                guard lifecycle.canRun, !Task.isCancelled, !rotationCancellationRequested else { return true }
                keyChange = failure == .cancelled ? nil : .failed
                rotationAccountID = nil
                return true
            }
            if case .needsPairingAgain(let retirement) = try await coordinator.status() {
                applyRetirement(retirement)
                keyChange = nil
                rotationAccountID = nil
                return true
            }
            keyChange = .finishing
        } catch {
            reportAccountFailure(error)
        }
        return false
    }

    private func restartAfterRotation(_ coordinator: SyncAccountCoordinator) async {
        do {
            try await refreshAccount(coordinator)
            try await startEngine(coordinator)
        } catch {
            reportAccountFailure(error)
        }
    }

    private static func retryDelay(_ error: SyncAccountError, minimum: UInt64) -> Duration {
        let retryAfter: UInt64?
        switch error {
        case .http(.rateLimited(let delay)), .engine(.http(.rateLimited(let delay))):
            retryAfter = delay
        default:
            retryAfter = nil
        }
        return .seconds(Int64(clamping: max(minimum, retryAfter ?? minimum)))
    }

    private func updateKeyChange(_ update: SyncKeyChangeUpdate) {
        guard lifecycle.canRun else { return }
        switch update {
        case .preparing:
            keyChange = .progress(message: "Preparing…", fraction: 0)
        case .encrypting(let completed, let total):
            keyChange = .progress(message: "Encrypting \(completed.formatted()) of \(total.formatted()) items",
                                  fraction: total > 0 ? Double(completed) / Double(total) : 0)
        case .uploading:
            keyChange = .progress(message: "Uploading encrypted records…", fraction: 1)
        case .committing, .finishing:
            keyChange = .finishing
        }
    }
}

#if os(iOS)
extension ServerSyncController {
    func syncForPush() async throws -> SyncPassResult? {
        await action?.wait()
        guard action == nil, drainingEngine == nil, pairingPoll == nil, rotation == nil,
              suspended, !Task.isCancelled,
              !FileManager.default.fileExists(atPath: leavingDirectory.path) else { return nil }
        let account = try openAccount()
        let coordinator = account.coordinator
        let state = try await coordinator.status()
        guard !Task.isCancelled else { return nil }
        if case .needsPairingAgain(let retirement) = state { applyRetirement(retirement) }
        guard case .active = state else { return nil }
        let engine = try await coordinator.makeEngine()
        let result = try await engine.pullAfterWake()
        account.reporting.completed(result)
        if let retirement = result.retirement { applyRetirement(retirement) }
        return result
    }
}
#endif

extension ServerSyncController {
    func canShare(_ clip: ClipboardItem) -> Bool {
        guard clip.type == .text || clip.type == .image, case .active = accountStatus, keyChange == nil,
              account != nil, !serverAddress.isEmpty else { return false }
        return allowsOffDeviceTransfer(of: clip)
    }

    func postShare(id: Data, ciphertext: Data, expiresAt: UInt64, oneView: Bool) async -> ClipSharePost {
        guard case .active = accountStatus, keyChange == nil, let account, !serverAddress.isEmpty else {
            return .failed("Yank couldn’t share this clip. Try again.")
        }
        guard acceptsActions, action == nil, !isBusy else { return .failed("Sync is busy. Try again.") }
        return await runAction(returning: .failed("Sync is busy. Try again.")) {
            do throws(SyncAccountError) {
                let created = try await account.coordinator.createShare(id: id, ciphertext: ciphertext,
                                                                        expiresAt: expiresAt, oneView: oneView)
                guard created == id else { return .failed("Yank couldn’t share this clip. Try again.") }
                return .created(created)
            } catch {
                switch error {
                case .needsPairingAgain(let retirement):
                    self.applyRetirement(retirement)
                    return .failed("Yank couldn’t share this clip. Try again.")
                case .http(.exists):
                    return .exists
                case .http(.tooLarge):
                    return .failed("This clip is too large to share.")
                case .http(.rateLimited):
                    return .failed("Too many links were created. Try again later.")
                case .busy, .accountOperationPending, .cancelled:
                    return .failed("Sync is busy. Try again.")
                default:
                    return .failed("Yank couldn’t share this clip. Try again.")
                }
            }
        }
    }

    func deleteShare(id: Data) async {
        guard case .active = accountStatus, keyChange == nil, let account, !serverAddress.isEmpty else { return }
        do throws(SyncAccountError) {
            try await account.coordinator.deleteShare(id: id)
        } catch {
            if case .needsPairingAgain(let retirement) = error {
                applyRetirement(retirement)
            }
            Log.app.warning("Could not revoke a share link after relock.")
        }
    }

    func allowsOffDeviceTransfer(of clip: ClipboardItem) -> Bool {
        do {
            if let clips = account?.clips { return try clips.canSend(clip) }
            let metadata = accountDirectory.appendingPathComponent("Metadata", isDirectory: true)
            guard FileManager.default.fileExists(atPath: metadata.path) else { return true }
            return try ClipsAdapter(store: store, metadataDirectory: metadata).canSend(clip)
        }
        catch {
            Log.app.warning("Could not check whether the clip is kept on this device.")
            return false
        }
    }
}

#if os(macOS)
extension ServerSyncController {
    var phoneTargets: [SyncDeviceRecord] {
        guard case .active = accountStatus, keyChange == nil else { return [] }
        return devices.filter {
            $0.platform.value == .iOS && $0.pushHandle.value != nil && $0.receivesClips?.value == true
        }
    }

    func phoneTargets(for clip: ClipboardItem) -> [SyncDeviceRecord] {
        guard clip.canPasteAsText, account != nil, allowsOffDeviceTransfer(of: clip) else { return [] }
        return phoneTargets
    }

    func sendToPhone(_ text: String, clipID: UUID, to target: Data) async -> Bool {
        guard !text.isEmpty, let account,
              let clip = store.itemsForSync().first(where: { $0.id == clipID && !$0.isDeleted }),
              phoneTargets(for: clip).contains(where: { $0.id == target }) else { return false }
        return await runAction(returning: false) { [self] in
            guard let current = store.itemsForSync().first(where: { $0.id == clipID && !$0.isDeleted }),
                  phoneTargets(for: current).contains(where: { $0.id == target }) else { return false }
            do throws(SyncAccountError) {
                try await account.coordinator.sendClip(text, clipID: clipID.syncBytes, to: target)
                return true
            } catch {
                switch error {
                case .needsPairingAgain(let retirement):
                    applyRetirement(retirement)
                case .deviceHasNoPushHandle, .http(.notFound):
                    actionError = "This phone can’t receive clips from Yank right now."
                case .http(.rateLimited):
                    actionError = "Too many clips were sent. Try again later."
                default:
                    actionError = "Yank couldn’t send this clip. Try again."
                }
                return false
            }
        }
    }
}
#endif

extension ServerSyncController {
    func refreshInboxTokens() async {
        guard case .active = accountStatus, keyChange == nil, let coordinator = account?.coordinator else { return }
        inboxTokensLoading = true
        defer { inboxTokensLoading = false }
        do throws(SyncAccountError) {
            let fetched = try await coordinator.listInboxTokens()
            inboxTokens = fetched.sorted { $0.created > $1.created }
        } catch .needsPairingAgain(let retirement) {
            applyRetirement(retirement)
        } catch {
            actionError = "Could not load inbox tokens."
        }
    }

    func createInboxToken(name: String, kind: SyncInboxTokenKind) async -> SyncIssuedInboxToken? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, case .active = accountStatus, keyChange == nil,
              let coordinator = account?.coordinator else { return nil }
        do throws(SyncAccountError) {
            let created = try await coordinator.createInboxToken(name: trimmed, kind: kind)
            await refreshInboxTokens()
            return created
        } catch .needsPairingAgain(let retirement) {
            applyRetirement(retirement)
            return nil
        } catch .http(.rateLimited) {
            actionError = "Too many inbox tokens. Revoke one before creating another."
            return nil
        } catch {
            actionError = "Could not create the inbox token."
            return nil
        }
    }

    func deleteInboxToken(id: String) async -> Bool {
        guard case .active = accountStatus, keyChange == nil,
              let coordinator = account?.coordinator else { return false }
        do throws(SyncAccountError) {
            try await coordinator.deleteInboxToken(id: id)
            inboxTokens.removeAll { $0.id == id }
            return true
        } catch .needsPairingAgain(let retirement) {
            applyRetirement(retirement)
            return false
        } catch {
            actionError = "Could not revoke the inbox token."
            return false
        }
    }

    func scheduleLibrarySync() {
        scheduleLibrarySync(fromRetry: false)
    }

    private func scheduleLibrarySync(fromRetry: Bool) {
        guard lifecycle.canRun, !stopped, !suspended, case .active = accountStatus, keyChange == nil else { return }
        if !fromRetry {
            libraryRetryTask?.cancel()
            libraryRetryTask = nil
            libraryRetryAttempts = 0
        }
        if librarySyncTask != nil {
            librarySyncAgain = true
            return
        }
        librarySyncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.librarySyncTask = nil }
            repeat {
                self.librarySyncAgain = false
                await self.syncSharedLibraries()
            } while self.librarySyncAgain && !Task.isCancelled && self.lifecycle.canRun
        }
    }

    private func assignRecoveryKey(_ key: SyncRecoveryPresentation?, fromKeyChange: Bool = false) {
        recoveryKey = key
        recoveryKeyFromKeyChange = key != nil && fromKeyChange
    }

    private func noteLibraryClosed(id: UUID, closesAt: Date? = nil) {
        let alreadyClosed = sharedLibraryStore.library(id: id)?.closed == true
        guard sharedLibraryStore.markClosed(id: id, closesAt: closesAt) else { return }
        pendingLibraryRotations.remove(id)
        if !alreadyClosed { scheduleLibrarySync() }
    }

    private func scheduleLibraryRetry(minimumDelay: UInt64 = 0) {
        guard lifecycle.canRun, !stopped, !suspended, case .active = accountStatus, keyChange == nil else { return }
        libraryRetryTask?.cancel()
        let exponent = min(libraryRetryAttempts, Self.libraryRotationRetryMaxExponent)
        let backoff = min(
            Self.libraryRotationRetryBaseSeconds * (UInt64(1) << exponent),
            Self.libraryRotationRetryMaxSeconds
        )
        let delaySeconds = max(backoff, minimumDelay)
        libraryRetryAttempts += 1
        libraryRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Int64(clamping: delaySeconds)))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.lifecycle.canRun else { return }
            self.libraryRetryTask = nil
            self.scheduleLibrarySync(fromRetry: true)
        }
    }

    private func cancelLibraryRetry(clearPending: Bool) {
        libraryRetryTask?.cancel()
        libraryRetryTask = nil
        libraryRetryAttempts = 0
        if clearPending {
            pendingLibraryRotations.removeAll()
        }
    }

    private static func retryAfterSeconds(for error: SyncAccountError) -> UInt64 {
        if case .http(.rateLimited(let retryAfter)) = error {
            return retryAfter ?? 0
        }
        return 0
    }

    private nonisolated static func logLibraryIssue(_ issue: SyncLibraryIssue) {
        if let recordID = issue.recordID {
            Log.app.warning("Shared library \(issue.libraryID, privacy: .public) record \(recordID, privacy: .public): \(issue.detail, privacy: .public)")
        } else {
            Log.app.warning("Shared library \(issue.libraryID, privacy: .public): \(issue.detail, privacy: .public)")
        }
    }

    private func withLibraryLock<T>(_ body: () async -> T) async -> T {
        if libraryOperationBusy {
            await withCheckedContinuation { continuation in
                libraryOperationWaiters.append(continuation)
            }
        }
        libraryOperationBusy = true
        defer {
            if !libraryOperationWaiters.isEmpty {
                let next = libraryOperationWaiters.removeFirst()
                next.resume()
            } else {
                libraryOperationBusy = false
            }
        }
        return await body()
    }

    func syncSharedLibraries() async {
        await withLibraryLock {
            await performSyncSharedLibraries()
        }
    }

    private func performSyncSharedLibraries() async {
        guard lifecycle.canRun, case .active = accountStatus, keyChange == nil,
              let coordinator = account?.coordinator else { return }
        let known: [String: (key: Data, epoch: UInt64)] = Dictionary(
            uniqueKeysWithValues: sharedLibraryStore.libraries.map { ($0.idHex, ($0.key, $0.epoch)) }
        )
        let fetched: SyncFetchedSharedLibraries
        do throws(SyncAccountError) {
            fetched = try await coordinator.fetchSharedLibraries(knownKeys: known, onIssue: Self.logLibraryIssue)
        } catch .needsPairingAgain(let retirement) {
            applyRetirement(retirement)
            return
        } catch .cancelled, .http(.cancelled), .http(.libraryClosed) {
            return
        } catch let error {
            Log.app.warning("Could not fetch shared libraries: \(String(describing: error), privacy: .public)")
            scheduleLibraryRetry(minimumDelay: Self.retryAfterSeconds(for: error))
            return
        }

        // Delete local state only after the server confirms the account lacks authorisation.
        for local in sharedLibraryStore.libraries where local.syncsWithAccount && !fetched.authorizedIDs.contains(local.idHex) {
            sharedLibraryStore.markDeleted(id: local.id)
            pendingLibraryRotations.remove(local.id)
        }
        for existingID in Array(librarySyncIssues.keys) where !fetched.authorizedIDs.contains(existingID) {
            librarySyncIssues.removeValue(forKey: existingID)
        }
        for issue in fetched.failed {
            librarySyncIssues[issue.libraryID] = issue.detail
        }
        for local in sharedLibraryStore.libraries {
            if let closesAt = fetched.unopenedClosedLibraries[local.idHex] {
                noteLibraryClosed(id: local.id, closesAt: closesAt)
            }
        }

        var remainingPendingRotations: Set<UUID> = []
        var retryMinimumDelay: UInt64 = 0

        for remote in fetched.opened {
            guard !Task.isCancelled, lifecycle.canRun else { return }
            librarySyncIssues.removeValue(forKey: remote.idHex)
            defer {
                if let notice = remote.notice { librarySyncIssues[remote.idHex] = notice }
            }
            let uuid: UUID
            do {
                uuid = try UUID(syncBytes: remote.id)
            } catch {
                Log.app.error("Skipping shared library \(remote.idHex, privacy: .public): invalid library ID (\(String(describing: error), privacy: .public))")
                continue
            }
            let applied = sharedLibraryStore.applyRemoteSummary(
                id: uuid, name: remote.name, key: remote.key, epoch: remote.epoch,
                owner: remote.owner, members: remote.members, serverPosition: remote.position,
                closed: remote.closed, closesAt: remote.closesAt
            )
            if !applied.saved {
                librarySyncIssues[remote.idHex] = "Could not save this library locally."
                if !remote.isClosed && remote.rekeyRequired && remote.owner == accountIDHex {
                    remainingPendingRotations.insert(uuid)
                }
                continue
            }
            if remote.position > applied.library.bookmark || applied.epochOrKeyChanged {
                _ = await pullLibrary(libraryID: uuid, coordinator: coordinator)
            }
            if remote.isClosed || applied.library.closed {
                pendingLibraryRotations.remove(uuid)
                continue
            }
            if remote.rekeyRequired {
                if remote.owner == accountIDHex {
                    pendingLibraryRotations.insert(uuid)
                    switch await performRotateLibrary(libraryID: uuid, removeMember: nil, coordinator: coordinator) {
                    case .rotated:
                        pendingLibraryRotations.remove(uuid)
                        if let live = sharedLibraryStore.library(id: uuid), !live.dirtySnippetIDs.isEmpty {
                            await pushDirtySnippets(libraryID: uuid, coordinator: coordinator)
                        }
                    case .notNeeded(let canPush):
                        pendingLibraryRotations.remove(uuid)
                        if canPush, let live = sharedLibraryStore.library(id: uuid), !live.dirtySnippetIDs.isEmpty {
                            await pushDirtySnippets(libraryID: uuid, coordinator: coordinator)
                        }
                    case .retryable(let retryAfter):
                        remainingPendingRotations.insert(uuid)
                        retryMinimumDelay = max(retryMinimumDelay, retryAfter)
                    case .closed:
                        pendingLibraryRotations.remove(uuid)
                    case .stopped:
                        return
                    }
                } else {
                    pendingLibraryRotations.remove(uuid)
                }
                continue
            }
            pendingLibraryRotations.remove(uuid)
            if let live = sharedLibraryStore.library(id: uuid), !live.dirtySnippetIDs.isEmpty {
                await pushDirtySnippets(libraryID: uuid, coordinator: coordinator)
            }
        }

        pendingLibraryRotations = remainingPendingRotations
        if !pendingLibraryRotations.isEmpty {
            scheduleLibraryRetry(minimumDelay: retryMinimumDelay)
        } else {
            cancelLibraryRetry(clearPending: false)
        }
    }

    private func pullLibrary(libraryID: UUID, coordinator: SyncAccountCoordinator,
                             fromStart: Bool = false) async -> Bool {
        guard let initial = sharedLibraryStore.library(id: libraryID) else { return false }
        let expectedEpoch = initial.epoch
        let key = initial.key
        var after: UInt64 = fromStart ? 0 : initial.bookmark
        var hadAnyFailure = false
        while !Task.isCancelled, lifecycle.canRun {
            let page: SyncPulledLibraryChanges
            do throws(SyncAccountError) {
                page = try await coordinator.pullSharedLibraryChanges(
                    libraryID: libraryID.syncBytes, key: key, epoch: expectedEpoch, after: after,
                    onIssue: Self.logLibraryIssue
                )
            } catch .http(.notFound) {
                sharedLibraryStore.markDeleted(id: libraryID)
                librarySyncIssues.removeValue(forKey: initial.idHex)
                return false
            } catch .http(.libraryClosed) {
                noteLibraryClosed(id: libraryID)
                return false
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return false
            } catch .cancelled, .http(.cancelled) {
                return false
            } catch {
                Log.app.warning("Could not pull shared library \(initial.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                return false
            }
            if page.epoch != expectedEpoch {
                librarySyncAgain = true
                return false
            }
            var incoming: [LauncherSnippet] = []
            var positions: [UUID: UInt64] = [:]
            var decodeFailures = 0
            for item in page.snippets {
                do {
                    let snippet = try SharedLibrarySnippetCodec.decode(item.json, id: item.id)
                    incoming.append(snippet)
                    positions[snippet.id] = item.position
                } catch {
                    decodeFailures += 1
                    Log.app.error("Skipping shared snippet \(Wire.hex(item.id), privacy: .public) in library \(initial.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            let pageClean = page.failedCount == 0 && decodeFailures == 0
            if !pageClean {
                hadAnyFailure = true
            }
            // Only advance bookmark when every snippet on this page decrypted and decoded cleanly.
            let nextBookmark: UInt64? = (!hadAnyFailure && pageClean) ? page.next : nil
            guard sharedLibraryStore.applyPulledPage(
                libraryID: libraryID, expectedEpoch: expectedEpoch,
                incoming: incoming, positions: positions,
                serverPosition: page.position, nextBookmark: nextBookmark,
                notifySync: !incoming.isEmpty
            ) != nil else {
                return false
            }
            if !page.more { break }
            if page.next <= after { return false }
            after = page.next
        }
        return !hadAnyFailure
    }

    private func pushDirtySnippets(libraryID: UUID, coordinator: SyncAccountCoordinator) async {
        guard let initial = sharedLibraryStore.library(id: libraryID), !initial.closed else { return }
        let dirtyIDs = Array(initial.dirtySnippetIDs)
        for snippetID in dirtyIDs {
            guard !Task.isCancelled, lifecycle.canRun else { return }
            guard let liveLib = sharedLibraryStore.library(id: libraryID) else { return }
            let expectedEpoch = liveLib.epoch
            let key = liveLib.key
            guard var snippet = liveLib.allSnippets.first(where: { $0.id == snippetID }) else {
                sharedLibraryStore.removeMissingDirtySnippet(libraryID: libraryID, expectedEpoch: expectedEpoch, snippetID: snippetID)
                continue
            }
            var basePos = liveLib.snippetPositions[snippetID]
            for _ in 0..<3 {
                let encoded: Data
                do {
                    encoded = try SharedLibrarySnippetCodec.encode(snippet)
                } catch {
                    Log.app.error("Could not encode shared snippet \(snippetID.uuidString, privacy: .public) in library \(liveLib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                    break
                }
                let sentSnapshot = snippet
                let outcome: SyncLibraryPushResult
                do throws(SyncAccountError) {
                    outcome = try await coordinator.pushSharedLibrarySnippet(
                        libraryID: libraryID.syncBytes, key: key, epoch: expectedEpoch,
                        snippetID: snippetID.syncBytes, json: encoded, basedOn: basePos,
                        onIssue: Self.logLibraryIssue
                    )
                } catch .http(.notFound) {
                    sharedLibraryStore.markDeleted(id: libraryID)
                    librarySyncIssues.removeValue(forKey: liveLib.idHex)
                    return
                } catch .http(.libraryClosed) {
                    noteLibraryClosed(id: libraryID)
                    return
                } catch .needsPairingAgain(let retirement) {
                    applyRetirement(retirement)
                    return
                } catch .cancelled, .http(.cancelled) {
                    return
                } catch {
                    Log.app.warning("Could not push shared snippet \(snippetID.uuidString, privacy: .public) in library \(liveLib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                    break
                }
                switch outcome {
                case .accepted(let pos, _):
                    let ack = sharedLibraryStore.acknowledgeSnippetPush(
                        libraryID: libraryID, expectedEpoch: expectedEpoch,
                        snippetID: snippetID, pushedSnippet: sentSnapshot, acceptedPosition: pos
                    )
                    if ack.stillDirty {
                        librarySyncAgain = true
                    }
                case .conflict(let remoteEpoch, let remote):
                    if remoteEpoch != expectedEpoch {
                        librarySyncAgain = true
                        return
                    }
                    if let remote {
                        do {
                            let remoteSnippet = try SharedLibrarySnippetCodec.decode(remote.json, id: remote.id)
                            guard let merged = sharedLibraryStore.reconcileConflictSnippet(
                                libraryID: libraryID, expectedEpoch: expectedEpoch,
                                remoteSnippet: remoteSnippet, remotePosition: remote.position
                            ) else {
                                return
                            }
                            snippet = merged
                            basePos = remote.position
                            continue
                        } catch {
                            Log.app.error("Could not decode conflicting shared snippet \(Wire.hex(remote.id), privacy: .public) in library \(liveLib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                            basePos = nil
                            continue
                        }
                    } else {
                        basePos = nil
                        continue
                    }
                case .rekeyRequired:
                    if liveLib.owner == accountIDHex {
                        pendingLibraryRotations.insert(libraryID)
                        librarySyncAgain = true
                    }
                    return
                }
                break
            }
        }
    }

    func createSharedLibrary(name: String) async -> SharedSnippetLibrary? {
        await withLibraryLock {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, case .active = accountStatus, keyChange == nil,
                  let coordinator = account?.coordinator else { return nil }
            do throws(SyncAccountError) {
                let created = try await coordinator.createSharedLibrary(name: trimmed)
                let uuid: UUID
                do {
                    uuid = try UUID(syncBytes: created.id)
                } catch {
                    Log.app.error("Created shared library \(created.idHex, privacy: .public) has invalid ID: \(String(describing: error), privacy: .public)")
                    actionError = "Could not create the library."
                    return nil
                }
                let lib = SharedSnippetLibrary(
                    id: uuid, name: created.name, key: created.key, epoch: created.epoch,
                    owner: created.owner, members: created.members, serverPosition: created.position,
                    updatedAt: Date(), closed: created.isClosed, closesAt: created.closesAt
                )
                guard sharedLibraryStore.upsert(lib, notifySync: true) else {
                    actionError = "Could not save the library locally."
                    return nil
                }
                signalLocalChange()
                return lib
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return nil
            } catch .http(.rateLimited) {
                actionError = "You have reached the library limit."
                return nil
            } catch {
                Log.app.warning("Could not create shared library: \(String(describing: error), privacy: .public)")
                actionError = "Could not create the library."
                return nil
            }
        }
    }

    func createSharedLibraryInvite(libraryID: UUID) async -> String? {
        await withLibraryLock {
            guard case .active = accountStatus, keyChange == nil,
                  let coordinator = account?.coordinator else { return nil }
            for attempt in 0..<2 {
                guard let lib = sharedLibraryStore.library(id: libraryID), !lib.closed else { return nil }
                do throws(SyncAccountError) {
                    return try await coordinator.createSharedLibraryInvite(
                        libraryID: lib.id.syncBytes, key: lib.key, expectedEpoch: lib.epoch
                    )
                } catch .libraryConflict where attempt == 0 {
                    await performSyncSharedLibraries()
                    continue
                } catch .needsPairingAgain(let retirement) {
                    applyRetirement(retirement)
                    return nil
                } catch .http(.rateLimited) {
                    actionError = "Too many active invites for this library."
                    return nil
                } catch .http(.libraryClosed) {
                    noteLibraryClosed(id: libraryID)
                    return nil
                } catch {
                    Log.app.warning("Could not create invite for library \(lib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                    actionError = "Could not create an invite link."
                    return nil
                }
            }
            actionError = "Could not create an invite link because the library was updated. Try again."
            return nil
        }
    }

    func joinSharedLibrary(inviteLink: String) async -> SharedSnippetLibrary? {
        await withLibraryLock {
            guard case .active = accountStatus, keyChange == nil,
                  let coordinator = account?.coordinator else { return nil }
            do throws(SyncAccountError) {
                let joined = try await coordinator.acceptSharedLibraryInvite(link: inviteLink)
                let uuid: UUID
                do {
                    uuid = try UUID(syncBytes: joined.id)
                } catch {
                    Log.app.error("Joined shared library \(joined.idHex, privacy: .public) has invalid ID: \(String(describing: error), privacy: .public)")
                    actionError = "Could not join the library. Check that the link matches your sync server."
                    return nil
                }
                let lib = SharedSnippetLibrary(
                    id: uuid, name: joined.name, key: joined.key, epoch: joined.epoch,
                    owner: joined.owner, members: joined.members, serverPosition: joined.position,
                    updatedAt: Date(), closed: joined.isClosed, closesAt: joined.closesAt
                )
                guard sharedLibraryStore.upsert(lib, notifySync: true) else {
                    actionError = "Could not save the library locally."
                    return nil
                }
                signalLocalChange()
                await performSyncSharedLibraries()
                return sharedLibraryStore.library(id: uuid) ?? lib
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return nil
            } catch .http(.notFound) {
                actionError = "That invite link is invalid, expired, or already used."
                return nil
            } catch .http(.exists) {
                actionError = "You are already a member of this library."
                return nil
            } catch .libraryConflict {
                actionError = "This library was updated before you joined. Ask the creator for a new invite link."
                return nil
            } catch .http(.libraryClosed) {
                actionError = SyncCopy.libraryClosed
                return nil
            } catch {
                Log.app.warning("Could not join shared library: \(String(describing: error), privacy: .public)")
                actionError = "Could not join the library. Check that the link matches your sync server."
                return nil
            }
        }
    }

    func leaveSharedLibrary(libraryID: UUID) async -> Bool {
        await withLibraryLock {
            guard case .active = accountStatus, keyChange == nil,
                  let coordinator = account?.coordinator,
                  let lib = sharedLibraryStore.library(id: libraryID) else { return false }
            do throws(SyncAccountError) {
                if lib.owner == accountIDHex {
                    guard !lib.closed else { return false }
                    try await coordinator.deleteSharedLibrary(libraryID: lib.id.syncBytes)
                } else {
                    try await coordinator.leaveSharedLibrary(libraryID: lib.id.syncBytes)
                }
                sharedLibraryStore.markDeleted(id: libraryID)
                librarySyncIssues.removeValue(forKey: lib.idHex)
                signalLocalChange()
                return true
            } catch .http(.notFound) {
                sharedLibraryStore.markDeleted(id: libraryID)
                librarySyncIssues.removeValue(forKey: lib.idHex)
                signalLocalChange()
                return true
            } catch .http(.libraryClosed) {
                noteLibraryClosed(id: libraryID)
                return false
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return false
            } catch {
                Log.app.warning("Could not leave shared library \(lib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                actionError = "Could not leave the library."
                return false
            }
        }
    }

    func removeSharedLibraryMember(libraryID: UUID, memberAccountID: String) async -> Bool {
        await withLibraryLock {
            guard case .active = accountStatus, keyChange == nil,
                  let coordinator = account?.coordinator else { return false }
            let outcome = await performRotateLibrary(
                libraryID: libraryID, removeMember: memberAccountID, coordinator: coordinator
            )
            if case .rotated = outcome { return true }
            return false
        }
    }

    private enum RotationSnapshotResult {
        case ready(summary: SyncOpenedLibrary, library: SharedSnippetLibrary)
        case moved
        case deleted
        case closed
        case stopped
        case failed(retryAfter: UInt64)
    }

    private enum LibraryRotationOutcome {
        case rotated
        case notNeeded(canPush: Bool)
        case retryable(retryAfter: UInt64)
        case closed
        case stopped
    }

    private func pullCompleteSnapshotForRotation(
        libraryID: UUID, coordinator: SyncAccountCoordinator
    ) async -> RotationSnapshotResult {
        guard let currentLocal = sharedLibraryStore.library(id: libraryID) else { return .deleted }
        guard !currentLocal.closed else { return .closed }
        let summary: SyncOpenedLibrary
        do throws(SyncAccountError) {
            summary = try await coordinator.fetchSharedLibrary(
                libraryID: libraryID.syncBytes, knownKey: currentLocal.key, knownEpoch: currentLocal.epoch
            )
        } catch .http(.notFound) {
            sharedLibraryStore.markDeleted(id: libraryID)
            return .deleted
        } catch .http(.libraryClosed) {
            noteLibraryClosed(id: libraryID)
            return .closed
        } catch .needsPairingAgain(let retirement) {
            applyRetirement(retirement)
            return .stopped
        } catch .cancelled, .http(.cancelled) {
            return .stopped
        } catch let error {
            Log.app.warning("Could not fetch library \(currentLocal.idHex, privacy: .public) before rotation: \(String(describing: error), privacy: .public)")
            return .failed(retryAfter: Self.retryAfterSeconds(for: error))
        }
        let applied = sharedLibraryStore.applyRemoteSummary(
            id: libraryID, name: summary.name, key: summary.key, epoch: summary.epoch,
            owner: summary.owner, members: summary.members, serverPosition: summary.position,
            closed: summary.closed, closesAt: summary.closesAt
        )
        guard applied.saved else { return .failed(retryAfter: 0) }

        var after: UInt64 = 0
        var lastPagePosition = summary.position
        while !Task.isCancelled, lifecycle.canRun {
            let page: SyncPulledLibraryChanges
            do throws(SyncAccountError) {
                page = try await coordinator.pullSharedLibraryChanges(
                    libraryID: libraryID.syncBytes, key: summary.key, epoch: summary.epoch, after: after,
                    onIssue: Self.logLibraryIssue
                )
            } catch .http(.notFound) {
                sharedLibraryStore.markDeleted(id: libraryID)
                return .deleted
            } catch .http(.libraryClosed) {
                noteLibraryClosed(id: libraryID)
                return .closed
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return .stopped
            } catch .cancelled, .http(.cancelled) {
                return .stopped
            } catch let error {
                Log.app.warning("Could not pull full snapshot for library \(summary.idHex, privacy: .public) before rotation: \(String(describing: error), privacy: .public)")
                return .failed(retryAfter: Self.retryAfterSeconds(for: error))
            }
            if page.epoch != summary.epoch || page.position != summary.position {
                return .moved
            }
            guard page.failedCount == 0 else {
                return .failed(retryAfter: 0)
            }
            var incoming: [LauncherSnippet] = []
            var positions: [UUID: UInt64] = [:]
            for item in page.snippets {
                do {
                    let snippet = try SharedLibrarySnippetCodec.decode(item.json, id: item.id)
                    incoming.append(snippet)
                    positions[snippet.id] = item.position
                } catch {
                    Log.app.error("Could not decode snippet \(Wire.hex(item.id), privacy: .public) in library \(summary.idHex, privacy: .public) before rotation: \(String(describing: error), privacy: .public)")
                    return .failed(retryAfter: 0)
                }
            }
            guard sharedLibraryStore.applyPulledPage(
                libraryID: libraryID, expectedEpoch: summary.epoch,
                incoming: incoming, positions: positions,
                serverPosition: page.position, nextBookmark: page.next,
                notifySync: !incoming.isEmpty
            ) != nil else {
                return .failed(retryAfter: 0)
            }
            lastPagePosition = page.position
            if !page.more { break }
            if page.next <= after { return .failed(retryAfter: 0) }
            after = page.next
        }
        guard !Task.isCancelled, lifecycle.canRun else {
            return .stopped
        }
        guard lastPagePosition == summary.position,
              let ready = sharedLibraryStore.library(id: libraryID), ready.epoch == summary.epoch else {
            return .failed(retryAfter: 0)
        }
        if summary.isClosed || ready.closed { return .closed }
        return .ready(summary: summary, library: ready)
    }

    private func performRotateLibrary(
        libraryID: UUID, removeMember: String?, coordinator: SyncAccountCoordinator
    ) async -> LibraryRotationOutcome {
        let userInitiated = removeMember != nil
        for _ in 0..<Self.libraryRotationMaxAttempts {
            let snapshot = await pullCompleteSnapshotForRotation(libraryID: libraryID, coordinator: coordinator)
            let summary: SyncOpenedLibrary
            let lib: SharedSnippetLibrary
            switch snapshot {
            case .ready(let s, let l):
                summary = s
                lib = l
            case .moved:
                continue
            case .deleted:
                return .notNeeded(canPush: false)
            case .closed:
                return .closed
            case .stopped:
                return .stopped
            case .failed(let retryAfter):
                if userInitiated {
                    actionError = "Could not load all snippets before removing that member. Try again."
                }
                return .retryable(retryAfter: retryAfter)
            }
            guard summary.owner == accountIDHex else {
                return .notNeeded(canPush: !summary.rekeyRequired)
            }
            if removeMember == nil, !summary.rekeyRequired {
                return .notNeeded(canPush: true)
            }
            if let removeMember, !summary.members.contains(where: { $0.accountId == removeMember }) {
                return .rotated
            }
            var encodedSnippets: [(id: Data, json: Data)] = []
            var rotatedSnippets: [UUID: LauncherSnippet] = [:]
            for snippet in lib.allSnippets {
                do {
                    let json = try SharedLibrarySnippetCodec.encode(snippet)
                    encodedSnippets.append((id: snippet.id.syncBytes, json: json))
                    rotatedSnippets[snippet.id] = snippet
                } catch {
                    Log.app.error("Could not encode shared snippet \(snippet.id.uuidString, privacy: .public) in library \(lib.idHex, privacy: .public) before rotation: \(String(describing: error), privacy: .public)")
                    if userInitiated {
                        actionError = "Could not re-encrypt snippets to remove that member."
                    }
                    return .retryable(retryAfter: 0)
                }
            }
            do throws(SyncAccountError) {
                let result = try await coordinator.rotateSharedLibrary(
                    libraryID: lib.id.syncBytes,
                    expectedEpoch: summary.epoch,
                    expectedPosition: summary.position,
                    removeMember: removeMember,
                    name: summary.name,
                    members: summary.members,
                    snippets: encodedSnippets,
                    onIssue: Self.logLibraryIssue
                )
                switch result.outcome {
                case .rotated(let updatedSummary):
                    guard sharedLibraryStore.applyRotationResult(
                        libraryID: libraryID, expectedEpoch: summary.epoch,
                        newKey: result.newKey, summary: updatedSummary,
                        rotatedSnippets: rotatedSnippets
                    ) else {
                        if userInitiated {
                            actionError = "Could not save the updated library key locally. Sync again to recover."
                        }
                        return .retryable(retryAfter: 0)
                    }
                    librarySyncIssues.removeValue(forKey: lib.idHex)
                    signalLocalChange()
                    _ = await pullLibrary(libraryID: libraryID, coordinator: coordinator, fromStart: true)
                    if let notice = result.notice { librarySyncIssues[lib.idHex] = notice }
                    if let removeMember, updatedSummary.members.contains(where: { $0.accountId == removeMember }) {
                        continue
                    }
                    return .rotated
                case .conflict:
                    continue
                }
            } catch .needsPairingAgain(let retirement) {
                applyRetirement(retirement)
                return .stopped
            } catch .cancelled, .http(.cancelled) {
                return .stopped
            } catch .http(.libraryClosed) {
                noteLibraryClosed(id: libraryID)
                return .closed
            } catch .missingLibraryMemberKey {
                if userInitiated {
                    actionError = "A member hasn’t finished setting up sync yet. Try removing this member again later."
                } else {
                    librarySyncIssues[lib.idHex] = "Waiting for a member to finish sync setup before rotating the key."
                }
                return .retryable(retryAfter: 0)
            } catch let error {
                if Self.isAmbiguousRotationError(error),
                   let recovered = await reconcileAmbiguousRotation(
                       libraryID: libraryID, previousEpoch: summary.epoch,
                       removeMember: removeMember, knownKey: lib.key, coordinator: coordinator
                   ) {
                    return recovered
                }
                Log.app.warning("Could not rotate library \(lib.idHex, privacy: .public): \(String(describing: error), privacy: .public)")
                if userInitiated {
                    actionError = "Could not remove that member."
                }
                return .retryable(retryAfter: Self.retryAfterSeconds(for: error))
            }
        }
        if userInitiated {
            actionError = "Could not remove that member because the library changed. Try again."
        }
        return .retryable(retryAfter: 0)
    }

    private static func isAmbiguousRotationError(_ error: SyncAccountError) -> Bool {
        switch error {
        case .http(.network), .http(.unreachable), .http(.badGateway), .http(.internalServer),
             .http(.invalidResponse), .http(.unexpectedStatus):
            true
        default:
            false
        }
    }

    private func reconcileAmbiguousRotation(
        libraryID: UUID, previousEpoch: UInt64, removeMember: String?,
        knownKey: Data, coordinator: SyncAccountCoordinator
    ) async -> LibraryRotationOutcome? {
        do throws(SyncAccountError) {
            let fetched = try await coordinator.fetchSharedLibrary(
                libraryID: libraryID.syncBytes, knownKey: knownKey, knownEpoch: previousEpoch
            )
            if fetched.isClosed {
                noteLibraryClosed(id: libraryID, closesAt: fetched.closesAt)
                return .closed
            }
            guard fetched.epoch > previousEpoch else { return nil }
            if let removeMember, fetched.members.contains(where: { $0.accountId == removeMember }) {
                return nil
            }
            let applied = sharedLibraryStore.applyRemoteSummary(
                id: libraryID, name: fetched.name, key: fetched.key, epoch: fetched.epoch,
                owner: fetched.owner, members: fetched.members, serverPosition: fetched.position,
                closed: fetched.closed, closesAt: fetched.closesAt
            )
            guard applied.saved else { return .retryable(retryAfter: 0) }
            librarySyncIssues.removeValue(forKey: fetched.idHex)
            signalLocalChange()
            _ = await pullLibrary(libraryID: libraryID, coordinator: coordinator, fromStart: true)
            return .rotated
        } catch .http(.libraryClosed) {
            noteLibraryClosed(id: libraryID)
            return .closed
        } catch {
            return nil
        }
    }

    @discardableResult
    func saveSharedSnippet(libraryID: UUID, id: UUID, name: String, keyword: String?, text: String) -> Bool {
        guard sharedLibraryStore.saveSnippet(in: libraryID, id: id, name: name, keyword: keyword, text: text) else {
            return false
        }
        scheduleLibrarySync()
        return true
    }

    @discardableResult
    func deleteSharedSnippet(libraryID: UUID, id: UUID) -> Bool {
        guard sharedLibraryStore.deleteSnippet(in: libraryID, id: id) else { return false }
        scheduleLibrarySync()
        return true
    }
}

extension ServerSyncController {
    func refreshServerDevices() async {
        guard let coordinator = account?.coordinator, case .active = accountStatus else { return }
        do throws(SyncAccountError) {
            let list = try await coordinator.serverDevices()
            guard !stopped, !Task.isCancelled else { return }
            if list != serverDevices { serverDevices = list }
        } catch {
            guard !stopped, !Task.isCancelled else { return }
            actionError = Self.deviceFailureMessage(error, whenRemoving: false)
        }
    }

    private static func deviceFailureMessage(_ error: SyncAccountError, whenRemoving: Bool) -> String {
        switch error {
        case .http(.currentDevice):
            "This is the device you are using. Remove it from another device."
        case .http(.deviceNotApproved):
            "This device is not approved yet. Approve it from a device that is already signed in."
        case .keyChainFull:
            "This account’s key has changed too many times. Change the account key instead."
        case .http(.network), .http(.unreachable):
            "Can’t reach this server. Check the connection."
        default:
            whenRemoving ? "Yank couldn’t remove that device. Try again." : "Yank couldn’t load your devices. Try again."
        }
    }
}
