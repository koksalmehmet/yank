// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncAccountError: Error, Equatable, Sendable {
    case crypto(SyncError), state(SyncError), http(SyncHTTPError), engine(SyncEngineError)
    case busy, cancelled, invalidConfiguration, invalidRecoveryKey, noAccountForRecoveryKey
    case accountAlreadyActive, noActiveAccount, missingSeed, enrollmentRequired, accountOperationPending
    case pairingAbandoned, pairingAlreadyUsed, pairingNotStarted, pairingAlreadyStarted, pairingExpired
    /// The account admits only devices that approve each other through pairing 2, so a device that types a code cannot join.
    case newDeviceNeedsUpdate
    /// The server did not return the recovery data of an account that was just given a recovery key.
    case recoverySetupNeeded
    /// The server is too old to change the account key.
    case keyRotationUnsupported
    /// The recovery key of this account is not kept on any device, and the person has already confirmed it.
    case recoveryKeyUnavailable
    /// Another device changed the account key and this device has not collected the new one yet.
    case syncCatchingUp
    case deviceHasNoPushHandle, incompleteSync([SyncRecordIssue])
    case libraryConflict, libraryHistoryConflict, libraryRollback, libraryUnverified, libraryActivationPending
    case missingLibraryMemberKey(String)
    case needsPairingAgain(SyncAccountRetirement)

    static func wrap(_ error: any Error) -> Self {
        switch error {
        case let typed as Self: typed
        case let typed as SyncHTTPError: .http(typed)
        case let typed as SyncEngineError: .engine(typed)
        case let typed as SyncError: typed == .inputOutput ? .state(typed) : .crypto(typed)
        case is CancellationError: .cancelled
        default: .state(.inputOutput)
        }
    }
}

public struct SyncRecoveryPresentation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountID: Data
    public let text: String
    public var description: String { "SyncRecoveryPresentation" }
    public var debugDescription: String { description }
}

public enum SyncAccountStatus: Equatable, Sendable {
    case empty, joining, active(accountID: Data, recoveryKeyUnconfirmed: Bool)
    case settingUp(address: SyncServerAddress)
    case needsPairingAgain(SyncAccountRetirement)
}

struct SyncLocalAccount: Codable, Equatable, Sendable {
    let id: Data
    let address: String
}

struct SyncAccountJournal: Codable, Sendable {
    struct Join: Codable, Sendable {
        enum Stage: String, Codable, Sendable { case verified, rebased, registered, abandoned }
        let account: SyncLocalAccount
        let profile: SyncDeviceProfile
        let requestHash: Data?
        var stage: Stage = .verified
    }

    struct Pairing: Codable, Sendable {
        let id: Data
        let expires: UInt64
    }

    let version: UInt8
    let deviceID: Data
    var active: SyncLocalAccount?
    var setup: Join?
    var setupCreationMayHaveRun: Bool?
    var joining: Join?
    var retiring: Data?
    var wakeTimes: [Data: [UInt64]]?
    var recoveryUnconfirmed = false
    var pairing: Pairing?
    var completedOfferDeviceID: Data?
    var completedJoinAccountID: Data?
    var receivedPairingCodes: [Data: UInt64]?
    var libraryRecords: [String: [Data: LocalLibraryRecord]]?

    init(deviceID: Data) {
        self.version = Wire.version
        self.deviceID = deviceID
    }
}

struct SyncAccountAccess: Sendable {
    let account: SyncLocalAccount
    let seed: Data
    let keys: AccountKeys
    let client: SyncServerClient
    let state: SyncState
    let devices: SyncDevices
}

public actor SyncAccountCoordinator {
    public nonisolated let deviceID: Data
    let directory: URL
    let sync: YankSync
    let vault: any SyncSeedVault
    let adapters: [any SyncCollectionAdapter]
    let libraryAdapter: (any SyncCollectionAdapter)?
    let inboxClips: (any SyncInboxClipMaking)?
    let transport: any SyncHTTPTransport
    let clock: @Sendable () -> UInt64
    let deviceKeys: any SyncDeviceKeyStore
    let grants: any SyncGrantStore
    private let requestHeaders: (any SyncRequestHeaderStore)?
    private let journalFile: URL
    var journal: SyncAccountJournal
    private var states: [Data: SyncState] = [:]
    private var clients: [String: SyncServerClient] = [:]
    var performingOperation = false
    /// Whether each server (by address) offers the key chain routes, learned from `info()`.
    var keyRotationServers: [String: Bool] = [:]
    var outgoingPairing: OutgoingSyncPairing?
    var incomingPairing: IncomingSyncPairing?

    public init(directory: URL, sync: YankSync, vault: any SyncSeedVault,
                adapters: [any SyncCollectionAdapter] = [],
                inboxClips: (any SyncInboxClipMaking)? = nil,
                transport: any SyncHTTPTransport = URLSessionSyncTransport(),
                deviceKeys: (any SyncDeviceKeyStore)? = nil,
                grants: (any SyncGrantStore)? = nil,
                requestHeaders: (any SyncRequestHeaderStore)? = nil) throws(SyncAccountError) {
        try self.init(directory: directory, sync: sync, vault: vault, adapters: adapters, inboxClips: inboxClips,
                      transport: transport, clock: { UInt64(max(0, Date().timeIntervalSince1970)) },
                      deviceKeys: deviceKeys, grants: grants, requestHeaders: requestHeaders)
    }

    init(directory: URL, sync: YankSync, vault: any SyncSeedVault,
         adapters: [any SyncCollectionAdapter] = [], inboxClips: (any SyncInboxClipMaking)? = nil,
         transport: any SyncHTTPTransport,
         clock: @escaping @Sendable () -> UInt64,
         deviceKeys: (any SyncDeviceKeyStore)? = nil,
         grants: (any SyncGrantStore)? = nil,
         requestHeaders: (any SyncRequestHeaderStore)? = nil) throws(SyncAccountError) {
        guard directory.isFileURL, !adapters.contains(where: { $0.collection == .account || $0.collection == .devices }),
              Set(adapters.map(\.collection)).count == adapters.count else { throw .invalidConfiguration }
        self.directory = directory
        self.sync = sync
        self.vault = vault
        self.adapters = adapters.filter { $0.collection != .libraries }
        self.libraryAdapter = adapters.first { $0.collection == .libraries }
        self.inboxClips = inboxClips
        self.transport = transport
        self.clock = clock
        #if canImport(CryptoKit)
        self.deviceKeys = deviceKeys ?? MemorySyncDeviceKeyStore()
        #else
        guard let deviceKeys else { throw .invalidConfiguration }
        self.deviceKeys = deviceKeys
        #endif
        self.grants = grants ?? MemorySyncGrantStore()
        self.requestHeaders = requestHeaders
        journalFile = directory.appendingPathComponent("account.json")
        do {
            try SyncDisk.createDirectory(directory)
            if FileManager.default.fileExists(atPath: journalFile.path) {
                try SyncDisk.makePrivate(journalFile)
                journal = try JSONDecoder().decode(SyncAccountJournal.self, from: Data(contentsOf: journalFile))
                guard journal.version == Wire.version, journal.deviceID.count == Wire.idSize else {
                    throw SyncError.invalidVersion
                }
            } else {
                journal = SyncAccountJournal(deviceID: try sync.makeDeviceID())
                try SyncDisk.write(JSONEncoder().encode(journal), to: journalFile)
            }
        } catch { throw .wrap(error) }
        deviceID = journal.deviceID
    }

    public func status() async throws(SyncAccountError) -> SyncAccountStatus {
        if let setup = journal.setup {
            do { return try .settingUp(address: SyncServerAddress(setup.account.address)) }
            catch { throw .state(error) }
        }
        if journal.joining != nil { return .joining }
        guard let account = journal.active else { return .empty }
        let state = try state(for: account.id)
        if let retired = await state.retirement {
            try await wipeRetiredChain(of: account)
            return .needsPairingAgain(retired)
        }
        return .active(accountID: account.id, recoveryKeyUnconfirmed: journal.recoveryUnconfirmed)
    }

    public func revokeOwnGrant() async {
        guard let account = journal.active ?? journal.joining?.account ?? journal.setup?.account else { return }
        if let known = states[account.id] {
            if await known.retirement != nil { return }
        } else if let loaded = try? state(for: account.id) {
            if await loaded.retirement != nil { return }
        }
        let address: SyncServerAddress
        do { address = try SyncServerAddress(account.address) } catch { return }
        await client(at: address).revokeOwnGrant(accountID: account.id)
    }

    public func serverAddress() throws(SyncAccountError) -> SyncServerAddress? {
        let pending = journal.setup?.account ?? journal.joining?.account
        if pending == nil, let pairing = incomingPairing { return pairing.request.address }
        guard let account = pending ?? journal.active else { return nil }
        do { return try SyncServerAddress(account.address) }
        catch { throw .state(error) }
    }

    public func setUp(address: SyncServerAddress, enrollmentToken: String, profile: SyncDeviceProfile)
        async throws(SyncAccountError) -> SyncRecoveryPresentation {
        try begin()
        defer { end() }
        do {
            try await finishRetirement()
            if let active = journal.active, journal.recoveryUnconfirmed, active.address == address.text {
                let access = try await access(to: active)
                guard await access.state.retirement == nil else { throw SyncAccountError.accountOperationPending }
                return try await presentation(access)
            }
            guard journal.active == nil else { throw SyncAccountError.accountAlreadyActive }
            guard journal.joining == nil, incomingPairing == nil else { throw SyncAccountError.accountOperationPending }
            if let pending = journal.setup, pending.account.address != address.text {
                throw SyncAccountError.accountOperationPending
            }
            var pending = journal.setup
            if let draft = pending, journal.setupCreationMayHaveRun == false,
               try await vault.load(for: draft.account.id) == nil { pending = nil }
            if pending == nil {
                let seed = try sync.makeSeed()
                let keys = try sync.accountKeys(seed: seed)
                let draft = SyncAccountJournal.Join(account: .init(id: keys.accountID, address: address.text),
                                                    profile: profile, requestHash: nil)
                try save {
                    $0.setup = draft
                    $0.setupCreationMayHaveRun = false
                }
                try await vault.store(seed, for: keys.accountID)
                pending = draft
            }
            guard let pending else { throw SyncAccountError.enrollmentRequired }
            let access = try await access(to: pending.account)
            if pending.stage == .verified {
                try await ensureSetupCreated(pending, access: access, enrollmentToken: enrollmentToken)
            }
            return try await completeSetup(pending, access: access)
        } catch { throw .wrap(error) }
    }

    public func resumeSetup() async throws(SyncAccountError) -> SyncRecoveryPresentation {
        try begin()
        defer { end() }
        do {
            if let pending = journal.setup {
                guard journal.setupCreationMayHaveRun != false else { throw SyncAccountError.enrollmentRequired }
                let access = try await access(to: pending.account)
                if pending.stage == .verified {
                    try await ensureSetupCreated(pending, access: access, enrollmentToken: nil)
                }
                return try await completeSetup(pending, access: access)
            }
            if let shown = try await recoveryKeyToConfirm() { return shown }
            throw SyncAccountError.enrollmentRequired
        } catch { throw .wrap(error) }
    }

    public func cancelSetup() async throws(SyncAccountError) {
        try begin()
        defer { end() }
        guard let pending = journal.setup else { return }
        guard journal.setupCreationMayHaveRun == false else { throw .accountOperationPending }
        do { try await discardSetup(pending) }
        catch { throw .wrap(error) }
    }

    private func ensureSetupCreated(_ pending: SyncAccountJournal.Join, access: SyncAccountAccess,
                                    enrollmentToken: String?) async throws {
        await access.client.rememberDeviceName(pending.profile.name)
        let mayExist = journal.setupCreationMayHaveRun != false
        if mayExist, try await setupAccountExists(access) {
            try save { $0.setup?.stage = .rebased }
            return
        }
        guard let enrollmentToken else { throw SyncAccountError.enrollmentRequired }
        if !mayExist { try save { $0.setupCreationMayHaveRun = true } }
        do {
            try await access.client.createAccount(access.keys, name: pending.profile.name, enrollmentToken: enrollmentToken)
        }
        catch {
            guard !mayExist, [.badRequest, .forbidden, .invalidRequest].contains(error) else { throw error }
            try save { $0.setupCreationMayHaveRun = false }
            try await discardSetup(pending)
            throw error
        }
        try save { $0.setup?.stage = .rebased }
    }

    private func setupAccountExists(_ access: SyncAccountAccess) async throws(SyncHTTPError) -> Bool {
        do {
            _ = try await access.client.changes(access.keys, after: 0, limit: 1)
            return true
        } catch .unauthorized, .invalidGrant, .accountUnknown { return false } catch { throw error }
    }

    private func discardSetup(_ pending: SyncAccountJournal.Join) async throws {
        try await vault.delete(for: pending.account.id)
        try await grants.delete(for: pending.account.id)
        try removeAccountState(for: pending.account.id)
        try save {
            $0.setup = nil
            $0.setupCreationMayHaveRun = nil
        }
    }

    private func completeSetup(_ pending: SyncAccountJournal.Join, access: SyncAccountAccess) async throws
        -> SyncRecoveryPresentation {
        try await writeMarker(access)
        try await register(pending, access: access)
        try await registerInboxKey(access)
        try await establishRecovery(access)
        let result = try await presentation(access)
        try save {
            $0.active = pending.account
            $0.setup = nil
            $0.setupCreationMayHaveRun = nil
            $0.pairing = nil
            $0.recoveryUnconfirmed = true
        }
        return result
    }

    @discardableResult
    public func recover(address: SyncServerAddress, recoveryKey: String, profile: SyncDeviceProfile)
        async throws(SyncAccountError) -> Data {
        try begin()
        defer { end() }
        do {
            guard journal.setup == nil, incomingPairing == nil else {
                throw SyncAccountError.accountOperationPending
            }
            let typed: Data
            do { typed = try sync.readRecoveryKey(recoveryKey) }
            catch { throw SyncAccountError.invalidRecoveryKey }
            let client = client(at: address)
            await client.rememberDeviceName(profile.name)
            let recovered = try await recoveredChain(typed, client: client)
            let seed = recovered?.chain ?? typed
            let keys = try sync.accountKeys(seed: seed)
            let account = SyncLocalAccount(id: keys.accountID, address: address.text)
            if let joining = journal.joining, joining.account != account || joining.requestHash != nil {
                throw SyncAccountError.accountOperationPending
            }
            if let active = journal.active {
                let current = try state(for: active.id)
                if active != account {
                    guard await current.retirement != nil else {
                        throw SyncAccountError.accountAlreadyActive
                    }
                } else if await current.retirement != nil {
                    throw SyncAccountError.noAccountForRecoveryKey
                }
            }
            if let recovered {
                _ = try await client.signIn(recovering: keys, recoveryAuthorityKey: recovered.authorityKey,
                                            name: profile.name)
            }
            try await checkMarker(keys, client: client)
            if journal.active == account {
                try await finishRetirement()
                return account.id
            }
            if journal.joining == nil {
                try save { $0.joining = .init(account: account, profile: profile, requestHash: nil) }
            }
            try await vault.store(seed, for: keys.accountID)
            return try await completeJoin(markerAlreadyVerified: true)
        } catch { throw .wrap(error) }
    }

    @discardableResult
    public func resumeJoin() async throws(SyncAccountError) -> Data {
        try begin()
        defer { end() }
        do {
            if journal.joining == nil, let active = journal.active {
                try await finishRetirement()
                return active.id
            }
            return try await completeJoin()
        } catch { throw .wrap(error) }
    }

    public func recoveryKeyToConfirm() async throws(SyncAccountError) -> SyncRecoveryPresentation? {
        guard let account = journal.active else { return nil }
        do {
            let unsettled = try await vault.load(for: slotID(.nextRecovery, owner: account.id)) != nil
            guard journal.recoveryUnconfirmed || unsettled else { return nil }
            guard try await state(for: account.id).retirement == nil else { return nil }
            let access = try await access(to: account)
            guard await access.state.retirement == nil else { return nil }
            try await settleNextRecovery(access)
            try await dropStaleUnconfirmedRecovery(access)
            guard journal.recoveryUnconfirmed else { return nil }
            return try await presentation(access)
        } catch { throw .wrap(error) }
    }

    public func confirmRecoveryKey(for accountID: Data) async throws(SyncAccountError) {
        guard !performingOperation else { throw .busy }
        guard journal.active?.id == accountID else { throw .noActiveAccount }
        do { try await vault.delete(for: slotID(.pendingRecovery, owner: accountID)) }
        catch { throw .wrap(error) }
        try save { $0.recoveryUnconfirmed = false }
    }

    public func makeEngine(onEvent: @escaping @Sendable (SyncEngineEvent) -> Void = { _ in })
        async throws(SyncAccountError) -> SyncEngine {
        try begin()
        defer { end() }
        guard journal.joining == nil else { throw .accountOperationPending }
        do {
            try await finishRetirement()
            var access = try await activeAccess()
            if await access.state.retirement == nil, let refreshed = try await maintainKeys(access) { access = refreshed }
            return try SyncEngine(client: access.client, keys: access.keys, sync: sync, state: access.state,
                                  adapters: adapters + [access.devices], inboxClips: inboxClips, onEvent: onEvent)
        } catch { throw .wrap(error) }
    }

    public func listDevices() async throws(SyncAccountError) -> [SyncDeviceRecord] {
        guard let account = journal.active else { throw .noActiveAccount }
        return await (try state(for: account.id)).deviceRecords()
    }

    public func updateDevice(_ profile: SyncDeviceProfile) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            try await access.devices.register(profile, requestHash: nil, now: clock())
        } catch { throw .wrap(error) }
    }

    func begin() throws(SyncAccountError) {
        guard !performingOperation else { throw .busy }
        guard !Task.isCancelled else { throw .cancelled }
        performingOperation = true
    }

    func end() { performingOperation = false }

    func save(_ change: (inout SyncAccountJournal) -> Void) throws(SyncAccountError) {
        var next = journal
        change(&next)
        do { try SyncDisk.write(JSONEncoder().encode(next), to: journalFile) }
        catch { throw .state(.inputOutput) }
        journal = next
    }

    func state(for id: Data) throws(SyncAccountError) -> SyncState {
        if let state = states[id] { return state }
        do {
            let state = try SyncState(directory: directory, accountID: id)
            states[id] = state
            return state
        } catch { throw .state(error) }
    }

    func removeAccountState(for id: Data) throws {
        let folder = directory.appendingPathComponent(Wire.hex(id), isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        states.removeValue(forKey: id)
    }

    func client(at address: SyncServerAddress) -> SyncServerClient {
        if let existing = clients[address.text] { return existing }
        let client = SyncServerClient(address: address, transport: transport, deviceKeys: deviceKeys, grants: grants,
                                      sync: sync, requestHeaders: requestHeaders, clock: clock)
        clients[address.text] = client
        return client
    }

    func access(to account: SyncLocalAccount, seed supplied: Data? = nil) async throws(SyncAccountError) -> SyncAccountAccess {
        do {
            let stored: Data?
            if let supplied { stored = supplied }
            else { stored = try await vault.load(for: account.id) }
            guard let seed = stored else {
                // A retired device has no key chain on purpose: it only has to pair again.
                if let retired = try await self.state(for: account.id).retirement { throw SyncAccountError.needsPairingAgain(retired) }
                throw SyncAccountError.missingSeed
            }
            let keys = try sync.accountKeys(seed: seed)
            guard keys.accountID == account.id else { throw SyncAccountError.missingSeed }
            let state = try state(for: account.id)
            let client = client(at: try SyncServerAddress(account.address))
            if let name = await state.snapshot().devices?[deviceID]?.name.value {
                await client.rememberDeviceName(name)
            }
            return SyncAccountAccess(account: account, seed: seed, keys: keys, client: client, state: state,
                                         devices: SyncDevices(state: state, deviceID: deviceID))
        } catch { throw .wrap(error) }
    }

    func registerInboxKey(_ access: SyncAccountAccess) async throws {
        let record = try sync.inboxKeyRecord(access.keys)
        do {
            try await access.client.putInboxKey(access.keys, record: record)
        } catch SyncHTTPError.inboxKeyDowngrade {} catch { throw error }
    }

    public func createShare(id: Data, ciphertext: Data, expiresAt: UInt64,
                            oneView: Bool) async throws(SyncAccountError) -> Data {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        do {
            return try await access.client.createShare(access.keys, id: id, ciphertext: ciphertext,
                                                       expiresAt: expiresAt, oneView: oneView)
        } catch {
            guard error == .accountUnknown else { throw .http(error) }
            do { try await access.state.markRetired(.unknown) }
            catch { throw .state(error) }
            throw .needsPairingAgain(.unknown)
        }
    }

    public func deleteShare(id: Data) async throws(SyncAccountError) {
        let access = try await activeAccess()
        do {
            try await access.client.deleteShare(access.keys, id: id)
        } catch {
            guard error == .accountUnknown else { throw .http(error) }
            do { try await access.state.markRetired(.unknown) }
            catch { throw .state(error) }
            throw .needsPairingAgain(.unknown)
        }
    }

    func activeAccess() async throws(SyncAccountError) -> SyncAccountAccess {
        guard let account = journal.active else { throw .noActiveAccount }
        return try await access(to: account)
    }

    func requireWritable(_ access: SyncAccountAccess) async throws(SyncAccountError) {
        if let retired = await access.state.retirement { throw .needsPairingAgain(retired) }
        guard journal.joining == nil else { throw .accountOperationPending }
    }

    /// The recovery key to show. An account with a separate recovery key shows it from the moment it was made until
    /// the person confirms; after that no device holds it. An account without one has its account key as recovery key.
    func presentation(_ access: SyncAccountAccess) async throws(SyncAccountError) -> SyncRecoveryPresentation {
        do {
            let pending = try await vault.load(for: slotID(.pendingRecovery, owner: access.account.id))
            guard let secret = pending ?? (access.seed.count == Wire.seedSize ? access.seed : nil) else {
                throw SyncAccountError.recoveryKeyUnavailable
            }
            return try SyncRecoveryPresentation(accountID: access.keys.accountID, text: sync.recoveryKey(seed: secret))
        } catch { throw .wrap(error) }
    }

    /// A device that learned it was removed has no use for the account's key chain, so the chain leaves the vault at
    /// once, and with it the key that could still read what the account sends. The recovery key it never saved and
    /// the secret of its wrap key are dead after the rotation, so they leave too.
    func wipeRetiredChain(of account: SyncLocalAccount) async throws(SyncAccountError) {
        do {
            try await vault.delete(for: account.id)
            try await vault.delete(for: slotID(.pendingRecovery, owner: account.id))
            try await vault.delete(for: slotID(.nextRecovery, owner: account.id))
            let thumbprint = try await client(at: SyncServerAddress(account.address)).deviceThumbprint()
            try await vault.delete(for: slotID(.wrapSecret, owner: thumbprint))
            if journal.recoveryUnconfirmed { try save { $0.recoveryUnconfirmed = false } }
        } catch { throw .wrap(error) }
    }

    func finishRetirement() async throws(SyncAccountError) {
        guard let old = journal.retiring else { return }
        do {
            if let state = states[old] {
                try await state.clearRetiredData()
            } else {
                let folder = directory.appendingPathComponent(Wire.hex(old), isDirectory: true)
                if FileManager.default.fileExists(atPath: folder.path) {
                    try await state(for: old).clearRetiredData()
                }
            }
            try await vault.delete(for: old)
            try await grants.delete(for: old)
            try save { $0.retiring = nil }
        } catch { throw .wrap(error) }
    }

    func releaseSharedLibraries() async throws(SyncError) {
        try await libraryAdapter?.releaseAfterAccountSuccession()
    }

    func install(_ access: SyncAccountAccess, pairingCompleted: Bool = false) async throws(SyncAccountError) {
        let predecessor = journal.active
        let old = predecessor?.id
        if let old, old != access.account.id {
            do { try await releaseSharedLibraries() }
            catch { throw .wrap(error) }
        }
        try save {
            $0.active = access.account
            $0.joining = nil
            $0.pairing = nil
            $0.recoveryUnconfirmed = false
            $0.completedJoinAccountID = pairingCompleted ? access.account.id : nil
            $0.completedOfferDeviceID = nil
            $0.retiring = old == access.account.id ? nil : old
            if old != access.account.id { $0.wakeTimes = nil }
            if let predecessor, predecessor.id != access.account.id {
                $0.libraryRecords?.removeValue(forKey: "\(predecessor.address)/\(Wire.hex(predecessor.id))")
            }
        }
        incomingPairing = nil
        outgoingPairing = nil
        try await finishRetirement()
    }

    func register(_ pending: SyncAccountJournal.Join, access: SyncAccountAccess, predecessor: SyncState? = nil)
        async throws {
        var profile = pending.profile
        let old = await predecessor?.snapshot()
        let prior = old?.devices?[deviceID]
        let current = await access.state.snapshot()
        if let prior, let rebased = current.devices?[deviceID] {
            let edits = old?.authoredDeviceFields?.unaccepted(current: prior, accepted: old?.acknowledgedDevice)
            let name = current.acknowledgedDevice == nil ? prior.name.value : rebased.name.value
            let platform = edits?.platform != nil || profile.platform == prior.platform.value
                ? rebased.platform.value : profile.platform
            let receivesClips = edits?.receivesClips != nil || profile.receivesClips == prior.receivesClips?.value
                ? rebased.receivesClips?.value : profile.receivesClips
            profile = try SyncDeviceProfile(name: name, platform: platform,
                                            receivesClips: receivesClips)
        } else if predecessor != nil {
            profile = try SyncDeviceProfile(name: prior?.name.value ?? profile.name, platform: profile.platform,
                                            receivesClips: profile.receivesClips)
        }
        let own = try await access.devices.register(profile, requestHash: pending.requestHash, now: clock())
        let engine = try SyncEngine(client: access.client, keys: access.keys, sync: sync, state: access.state,
                                    adapters: [access.devices])
        try await engine.publishDevice(own, adapter: access.devices)
    }
}

extension SyncState {
    func clearRetiredData() throws(SyncError) {
        guard let retirement else { throw .invalidRecord }
        try update {
            $0 = Contents()
            $0.retirement = retirement
        }
        do {
            if FileManager.default.fileExists(atPath: stagingDirectory.path) {
                try FileManager.default.removeItem(at: stagingDirectory)
            }
        } catch { throw .inputOutput }
    }
}
