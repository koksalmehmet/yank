// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncEngineError: Error, Equatable, Sendable {
    case http(SyncHTTPError)
    case invalidConfiguration, incompatibleServer, alreadyRunning, cancelled, accountOperationPending
    case state(SyncError), adapter(SyncError), record(SyncError), file(SyncError)
    case fileDownload(SyncHTTPError)
    case recordTooLarge, fileTooLarge, conflictsExhausted
}

public enum SyncEngineStatus: Equatable, Sendable {
    case idle, syncing, waiting, frozen, waitingForNetwork
    case failed(SyncEngineError)
    case needsPairingAgain(SyncAccountRetirement)

    public static func failure(_ error: SyncEngineError) -> Self {
        switch error {
        case .http(.network), .fileDownload(.network): .waitingForNetwork
        case .http(.frozen): .frozen
        default: .failed(error)
        }
    }
}

public struct SyncRecordIssue: Equatable, Sendable {
    public let id: SyncRecordID
    public let error: SyncEngineError
}

public enum SyncEngineEvent: Sendable {
    case status(SyncEngineStatus)
    case recordError(SyncRecordIssue)
    case passCompleted(SyncPassResult)
}

public struct SyncPassResult: Sendable {
    public fileprivate(set) var issues: [SyncRecordIssue] = []
    public fileprivate(set) var frozen = false
    public fileprivate(set) var retirement: SyncAccountRetirement?
    public fileprivate(set) var shouldWakePhones = false
    public fileprivate(set) var inboxArrivals = 0
    public fileprivate(set) var librariesChanged = false
}

public actor SyncEngine {
    let client: SyncServerClient
    let keys: AccountKeys
    let sync: YankSync
    let state: SyncState
    let adapters: [RecordCollection: any SyncCollectionAdapter]
    let inboxClips: (any SyncInboxClipMaking)?
    private let onEvent: @Sendable (SyncEngineEvent) -> Void
    let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private var poll: Task<SyncChangePage, any Error>?
    private var localChange: UInt64 = 0
    var uploadedChanges: UInt64 = 0
    var inboxWatermark: Int?
    var librariesWatermark: UInt64?
    var inboxKeyRegistered = false
    struct PendingInboxDeletion: Sendable {
        var attempts: Int
        var nextAttempt: Date
    }
    var pendingInboxDeletions: [String: PendingInboxDeletion] = [:]
    var reportedUnopenableInboxIDs: Set<String> = []
    private var retirement: SyncAccountRetirement?
    private static let freezeRetry: Duration = .seconds(30)
    static let inboxDeleteBaseDelay: TimeInterval = 5
    static let inboxDeleteMaxDelay: TimeInterval = 300
    static let inboxDeleteMaxExponent = 6
    static let inboxDeleteFreezeDelay: TimeInterval = 30
    private static let inventoryInterval: TimeInterval = 7 * 24 * 60 * 60
    public private(set) var status: SyncEngineStatus = .idle

    public init(client: SyncServerClient, keys: AccountKeys, sync: YankSync, state: SyncState,
                adapters: [any SyncCollectionAdapter], inboxClips: (any SyncInboxClipMaking)? = nil,
                onEvent: @escaping @Sendable (SyncEngineEvent) -> Void = { _ in }) throws(SyncEngineError) {
        try self.init(client: client, keys: keys, sync: sync, state: state, adapters: adapters,
                      inboxClips: inboxClips, onEvent: onEvent, now: { Date() },
                      sleep: { try await Task.sleep(for: $0) })
    }

    init(client: SyncServerClient, keys: AccountKeys, sync: YankSync, state: SyncState,
         adapters: [any SyncCollectionAdapter], inboxClips: (any SyncInboxClipMaking)? = nil,
         onEvent: @escaping @Sendable (SyncEngineEvent) -> Void = { _ in },
         now: @escaping @Sendable () -> Date,
         sleep: @escaping @Sendable (Duration) async throws -> Void) throws(SyncEngineError) {
        var byCollection: [RecordCollection: any SyncCollectionAdapter] = [:]
        for adapter in adapters {
            guard byCollection.updateValue(adapter, forKey: adapter.collection) == nil else {
                throw .invalidConfiguration
            }
        }
        guard keys.accountID == state.accountID else { throw .invalidConfiguration }
        self.client = client
        self.keys = keys
        self.sync = sync
        self.state = state
        self.adapters = byCollection
        self.inboxClips = inboxClips
        self.onEvent = onEvent
        self.now = now
        self.sleep = sleep
    }

    public func signalLocalChange() {
        localChange &+= 1
        poll?.cancel()
    }

    @discardableResult
    public func syncOnce() async throws(SyncEngineError) -> SyncPassResult {
        try await syncOnce(mode: .normal)
    }

    public func pullAfterWake() async throws(SyncEngineError) -> SyncPassResult {
        try await syncOnce(mode: .wake)
    }

    enum PassMode { case normal, rotation, wake }

    private func syncOnce(mode: PassMode) async throws(SyncEngineError) -> SyncPassResult {
        guard await state.acquireEngine() else { throw .alreadyRunning }
        do {
            let result = try await performOnce(mode: mode)
            await state.releaseEngine()
            return result
        } catch {
            await state.releaseEngine()
            throw error
        }
    }

    public func run() async throws(SyncEngineError) {
        guard await state.acquireEngine() else { throw .alreadyRunning }
        do {
            try await runLoop()
            await state.releaseEngine()
        } catch {
            await state.releaseEngine()
            throw error
        }
    }

    func performOnce(mode: PassMode, freeze: SyncFreezeLease? = nil) async throws(SyncEngineError)
        -> SyncPassResult {
        inboxWatermark = nil
        librariesWatermark = nil
        inboxKeyRegistered = false
        pendingInboxDeletions = [:]
        var result = SyncPassResult()
        do throws(SyncEngineError) {
            if let retired = try await retiredAccount() { return retiredResult(retired, result) }
            if mode != .rotation, await state.pendingKeyChange != nil { throw SyncEngineError.accountOperationPending }
            try await pass(info: limits(), firstPage: nil, result: &result, mode: mode, freeze: freeze)
            complete(&result, healthy: .idle)
            return result
        } catch .http(.frozen) {
            result.frozen = true
            complete(&result, healthy: .idle)
            return result
        } catch {
            if let retired = try await handleFailure(error) { return retiredResult(retired, result) }
            throw error
        }
    }

    private func runLoop() async throws(SyncEngineError) {
        inboxWatermark = nil
        librariesWatermark = nil
        inboxKeyRegistered = false
        pendingInboxDeletions = [:]
        var failures = 0
        var firstPage: SyncChangePage?
        var info: SyncServerInfo?
        var queriedAt: Date?
        while !Task.isCancelled {
            var result = SyncPassResult()
            let generation = localChange
            do throws(SyncEngineError) {
                if let retired = try await retiredAccount() {
                    _ = retiredResult(retired, result)
                    return
                }
                guard await state.pendingKeyChange == nil else { throw SyncEngineError.accountOperationPending }
                let current: SyncServerInfo
                if let info, let queriedAt, now().timeIntervalSince(queriedAt) < Self.inventoryInterval {
                    current = info
                } else {
                    current = try await limits()
                    info = current
                    queriedAt = now()
                }
                try await pass(info: current, firstPage: firstPage, result: &result)
                firstPage = nil
                failures = 0
                complete(&result, healthy: .waiting)
                if result.frozen {
                    try await pause(Self.freezeRetry)
                } else if !result.issues.isEmpty {
                    try await pause(.seconds(5))
                } else {
                    firstPage = try await waitForChanges(info: current, generation: generation)
                }
            } catch .http(.frozen) {
                firstPage = nil
                failures = 0
                result.frozen = true
                complete(&result, healthy: .waiting)
                do { try await pause(Self.freezeRetry) }
                catch { if !Task.isCancelled { throw error } }
            } catch {
                firstPage = nil
                if let retired = try await handleFailure(error) {
                    _ = retiredResult(retired, result)
                    return
                }
                if error == .cancelled || error == .http(.cancelled) || Task.isCancelled { break }
                if error == .incompatibleServer || error == .accountOperationPending { throw error }
                info = nil
                failures = min(failures + 1, 6)
                let backoff = Double(1 << (failures - 1)) * Double.random(in: 0.75...1.25)
                do {
                    if case .http(.rateLimited(let retryAfter)) = error, let retryAfter {
                        try await honorRetryAfter(retryAfter, minimum: backoff)
                    } else {
                        try await pause(.seconds(backoff))
                    }
                } catch {
                    if Task.isCancelled { break }
                    throw error
                }
            }
        }
        publish(.idle)
    }

    private func honorRetryAfter(_ seconds: UInt64, minimum: Double) async throws(SyncEngineError) {
        let chunk: UInt64 = 24 * 60 * 60
        var remaining = seconds
        while remaining > chunk {
            try await pause(.seconds(Int64(chunk)))
            remaining -= chunk
        }
        try await pause(.seconds(max(Double(remaining), minimum)))
    }

    private func pause(_ duration: Duration) async throws(SyncEngineError) {
        do { try await sleep(duration) }
        catch { throw .cancelled }
    }

    private func waitForChanges(info: SyncServerInfo, generation: UInt64) async throws(SyncEngineError) -> SyncChangePage? {
        while generation == localChange {
            try checkCancellation()
            if hasDueInboxDeletion() { return nil }
            let waitSeconds = inboxDeletionWaitSeconds(maxWait: info.maxWaitSeconds)
            if info.maxWaitSeconds == 0 {
                try await pause(.seconds(min(1, nextInboxDeletionDelay() ?? 1)))
                if hasDueInboxDeletion() { return nil }
            }
            let bookmark = await state.bookmark
            if generation != localChange { return nil }
            let task = Task { [client, keys] in
                try await client.changes(keys, after: bookmark, wait: waitSeconds)
            }
            poll = task
            defer { poll = nil }
            do {
                let page = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                try checkCancellation()
                let inboxChanged = inboxWatermark.map { $0 != page.inbox } ?? true
                let librariesChanged = librariesWatermark.map { $0 != page.libraries } ?? true
                if !page.records.isEmpty || page.more || page.next != bookmark || inboxChanged || librariesChanged { return page }
            } catch let error as SyncHTTPError {
                if error == .cancelled, generation != localChange, !Task.isCancelled { return nil }
                throw .http(error)
            } catch let error as SyncEngineError {
                throw error
            } catch {
                throw .http(.invalidResponse)
            }
            if hasDueInboxDeletion() { return nil }
            let snapshot = await state.snapshot()
            if inventoryDue(snapshot) || snapshot.retirement != nil { return nil }
        }
        return nil
    }

    func limits() async throws(SyncEngineError) -> SyncServerInfo {
        try checkCancellation()
        do {
            let info = try await client.info()
            guard info.versions.contains(Int(Wire.version)) else { throw SyncEngineError.incompatibleServer }
            return info
        } catch let error as SyncHTTPError {
            throw .http(error)
        } catch let error as SyncEngineError {
            throw error
        } catch {
            throw .http(.invalidResponse)
        }
    }

    private func retiredAccount() async throws(SyncEngineError) -> SyncAccountRetirement? {
        if let retirement {
            if await state.retirement == nil {
                do { try await state.markRetired(retirement) }
                catch { throw .state(error) }
            }
            return retirement
        }
        return await state.retirement
    }

    private func handleFailure(_ error: SyncEngineError) async throws(SyncEngineError) -> SyncAccountRetirement? {
        let retired: SyncAccountRetirement
        switch error {
        case .http(.moved(let successor)): retired = .moved(successor: successor)
        case .http(.accountUnknown): retired = .unknown
        case .cancelled, .http(.cancelled), .accountOperationPending:
            publish(.idle)
            return nil
        default:
            if let retirement {
                publish(.needsPairingAgain(retirement))
                throw error
            }
            publish(.failure(error))
            try await save { $0.needsInventory = true }
            return nil
        }
        retirement = retired
        publish(.needsPairingAgain(retired))
        do { try await state.markRetired(retired) }
        catch { throw .state(error) }
        return retired
    }

    private func retiredResult(_ retirement: SyncAccountRetirement, _ current: SyncPassResult) -> SyncPassResult {
        publish(.needsPairingAgain(retirement))
        var result = current
        result.retirement = retirement
        onEvent(.passCompleted(result))
        return result
    }

    private func complete(_ result: inout SyncPassResult, healthy: SyncEngineStatus) {
        if result.frozen {
            publish(.frozen)
        } else if let issue = result.issues.first {
            publish(.failure(issue.error))
        } else {
            publish(healthy)
        }
        onEvent(.passCompleted(result))
    }

    private func publish(_ next: SyncEngineStatus) {
        guard status != next else { return }
        status = next
        onEvent(.status(next))
    }

    func checkCancellation() throws(SyncEngineError) {
        if Task.isCancelled { throw .cancelled }
    }

    func checkWritable() async throws(SyncEngineError) {
        try checkCancellation()
        switch try await retiredAccount() {
        case .moved(let successor): throw .http(.moved(successor: successor))
        case .unknown: throw .http(.unauthorized)
        case nil: break
        }
    }

    func save(_ change: @Sendable (inout SyncState.Contents) -> Void) async throws(SyncEngineError) {
        do { try await state.update(change) }
        catch { throw .state(error) }
    }

    func recordInboxIssue(_ issue: SyncRecordIssue, into result: inout SyncPassResult) {
        if !result.issues.contains(issue) {
            result.issues.append(issue)
        }
        onEvent(.recordError(issue))
    }

    func reportUnopenableInboxItem(_ id: String) {
        guard reportedUnopenableInboxIDs.insert(id).inserted else { return }
        let bytes = Wire.readHexID(id) ?? Data(repeating: 0, count: Wire.idSize)
        guard let recordID = try? SyncRecordID(collection: .clips, id: bytes) else { return }
        onEvent(.recordError(SyncRecordIssue(id: recordID, error: .record(.inboxNeedsAnotherDevice))))
    }

    private func pass(info: SyncServerInfo, firstPage: SyncChangePage?,
                      result: inout SyncPassResult, mode: PassMode = .normal, freeze: SyncFreezeLease? = nil)
        async throws(SyncEngineError) {
        publish(.syncing)
        let snapshot = await state.snapshot()
        try prepareStaging(snapshot)
        let previousUploads = uploadedChanges
        var inboxArrivals = 0
        var imported = false
        var discardPage = false
        if mode == .normal {
            do {
                try await registerInboxKeyIfNeeded()
                let decision = inboxImportDecision(firstPage)
                discardPage = decision.discardPage
                if decision.shouldImport {
                    try await importWaitingInbox(info: info, arrivals: &inboxArrivals, result: &result)
                    imported = inboxArrivals > 0
                    discardPage = discardPage || imported
                }
                try await retryPendingInboxDeletions()
            } catch .http(.frozen) {
                result.frozen = true
            } catch { throw error }
        }
        var unavailable: Set<SyncRecordID> = []
        try await pullSettingsBeforeClips(info: info)
        if mode != .wake, snapshot.needsInventory {
            try await inventory(info: info, unavailable: &unavailable, result: &result, freeze: freeze)
        }
        let prePull = inboxWatermark
        let preLibraries = librariesWatermark
        try await pull(info: info, firstPage: discardPage ? nil : firstPage, unavailable: &unavailable,
                       result: &result, freeze: freeze, singlePage: mode == .wake)
        if preLibraries == nil || preLibraries != librariesWatermark {
            result.librariesChanged = true
        }
        if mode == .normal, !result.frozen, inboxClips != nil,
           prePull != inboxWatermark || (imported && (inboxWatermark ?? 0) > 0) {
            let beforePostPull = inboxArrivals
            do {
                try await importWaitingInbox(info: info, arrivals: &inboxArrivals, result: &result)
            } catch .http(.frozen) {
                result.frozen = true
            } catch { throw error }
            if inboxArrivals > beforePostPull {
                try await pull(info: info, firstPage: nil, unavailable: &unavailable, result: &result,
                               freeze: freeze, singlePage: false)
            }
        }
        if mode == .wake { return }
        let inventoryNeeded = inventoryDue(await state.snapshot())
        if !snapshot.needsInventory, mode == .rotation || inventoryNeeded {
            try await inventory(info: info, unavailable: &unavailable, result: &result, freeze: freeze)
        }
        if mode == .normal, !result.frozen {
            do {
                try await push(info: info, unavailable: unavailable, result: &result)
                var pushAvailable = info.push
                #if DEBUG && os(macOS)
                pushAvailable = pushAvailable || SyncPushOutbox.directory != nil
                #endif
                result.shouldWakePhones = pushAvailable && previousUploads != uploadedChanges
                try await deleteRemovedFiles()
            } catch .http(.frozen) {
                result.frozen = true
            } catch { throw error }
        }
        result.inboxArrivals = inboxArrivals
    }

    private func inventoryDue(_ snapshot: SyncState.Contents) -> Bool {
        snapshot.needsInventory
            || snapshot.lastInventory.map { now().timeIntervalSince($0) >= Self.inventoryInterval } ?? true
    }

    private func pullSettingsBeforeClips(info: SyncServerInfo) async throws(SyncEngineError) {
        guard adapters[.clips] != nil, let adapter = adapters[.settings] else { return }
        let id: SyncRecordID
        do { id = try SyncRecordID(collection: .settings, id: Data(repeating: 0, count: Wire.idSize)) }
        catch { throw .invalidConfiguration }
        let record: SyncRemoteRecord
        do { record = try await client.getRecord(keys, id) }
        catch where error == .notFound { return }
        catch { throw .http(error) }
        guard await state.agreement(for: id)?.position ?? 0 < record.entry.position else { return }
        let opened = try await readItem(record, id: id, adapter: adapter, info: info)
        let result = try await merge([opened], using: adapter)
        if !result.retryIDs.isEmpty, let error = opened.fileErrors.first { throw error }
        try await storeAgreements([id: opened.agreement])
    }

    private func pull(info: SyncServerInfo, firstPage: SyncChangePage?, unavailable: inout Set<SyncRecordID>,
                      result: inout SyncPassResult, freeze: SyncFreezeLease?, singlePage: Bool)
        async throws(SyncEngineError) {
        var buffered = firstPage
        var after = await state.bookmark
        var canAdvance = true
        while true {
            try checkCancellation()
            try await freeze?.renewIfDue()
            let page: SyncChangePage
            if let bufferedPage = buffered {
                page = bufferedPage
                buffered = nil
            } else {
                do { page = try await client.changes(keys, after: after) }
                catch { throw .http(error) }
            }
            var position = after
            var records: [(SyncRemoteRecord, SyncRecordID)] = []
            for record in page.records {
                guard record.entry.position > position else { throw .http(.invalidResponse) }
                position = record.entry.position
                if let id = try collectionRecordID(record.entry) { records.append((record, id)) }
            }
            guard page.next == position, !page.more || position > after else { throw .http(.invalidResponse) }
            inboxWatermark = page.inbox
            librariesWatermark = page.libraries
            let agreements = try await applyPage(records, info: info, unavailable: &unavailable,
                                                 result: &result, freeze: freeze)
            try checkCancellation()
            canAdvance = canAdvance && unavailable.isEmpty
            let bookmark = canAdvance && page.next != after ? page.next : nil
            try await storeAgreements(agreements, bookmark: bookmark)
            if singlePage || !page.more { return }
            after = page.next
        }
    }

    private func inventory(info: SyncServerInfo, unavailable: inout Set<SyncRecordID>,
                           result: inout SyncPassResult, freeze: SyncFreezeLease?) async throws(SyncEngineError) {
        var cursor: String?
        while true {
            try checkCancellation()
            try await freeze?.renewIfDue()
            let page: SyncRecordPage
            do { page = try await client.listRecords(keys, after: cursor) }
            catch { throw .http(error) }
            var previous = cursor ?? ""
            var records: [(SyncRemoteRecord, SyncRecordID)] = []
            for entry in page.records {
                let current = entry.collection + "/" + entry.id
                guard current > previous, entry.position > 0 else { throw .http(.invalidResponse) }
                previous = current
                guard let id = try collectionRecordID(entry) else { continue }
                if freeze != nil, id.collection != .account, id.collection != .libraries, adapters[id.collection] == nil {
                    throw .invalidConfiguration
                }
                guard adapters[id.collection] != nil,
                      await state.agreement(for: id)?.position ?? 0 < entry.position else { continue }
                try await freeze?.renewIfDue()
                let record: SyncRemoteRecord
                do { record = try await client.getRecord(keys, id) }
                catch { throw .http(error) }
                guard record.entry.position >= entry.position else { throw .http(.invalidResponse) }
                records.append((record, id))
            }
            guard page.next == previous, !page.more || previous != (cursor ?? "") else {
                throw .http(.invalidResponse)
            }
            let agreements = try await applyPage(records, info: info, unavailable: &unavailable,
                                                 result: &result, freeze: freeze)
            let checkedAt = page.more ? nil : now()
            try await storeAgreements(agreements, inventoryAt: checkedAt, complete: unavailable.isEmpty)
            if !page.more { return }
            cursor = page.next
        }
    }

    private func storeAgreements(_ agreements: [SyncRecordID: SyncAgreement], bookmark: UInt64? = nil,
                                 inventoryAt: Date? = nil, complete: Bool = true) async throws(SyncEngineError) {
        guard !agreements.isEmpty || bookmark != nil || inventoryAt != nil else { return }
        try await save { current in
            for (id, agreement) in agreements {
                current.records[id, default: SyncState.RecordState()].agreement = agreement
            }
            if let bookmark { current.bookmark = bookmark }
            if let inventoryAt {
                current.lastInventory = inventoryAt
                current.needsInventory = !complete
            }
        }
    }

    private func collectionRecordID(_ entry: SyncRecordEntry) throws(SyncEngineError) -> SyncRecordID? {
        guard RecordCollection(rawValue: entry.collection) != nil else { return nil }
        do { return try entry.recordID() }
        catch { throw .http(.invalidResponse) }
    }

    private func applyPage(_ records: [(SyncRemoteRecord, SyncRecordID)], info: SyncServerInfo,
                           unavailable: inout Set<SyncRecordID>,
                           result: inout SyncPassResult, freeze: SyncFreezeLease?)
        async throws(SyncEngineError) -> [SyncRecordID: SyncAgreement] {
        var batches: [RecordCollection: [OpenedItem]] = [:]
        var collections: [RecordCollection] = []
        for (record, id) in records {
            if id.collection == .libraries { result.librariesChanged = true }
            guard let adapter = adapters[id.collection],
                  await state.agreement(for: id)?.position ?? 0 < record.entry.position else { continue }
            try await freeze?.renewIfDue()
            do {
                let opened = try await readItem(record, id: id, adapter: adapter, info: info)
                if batches[id.collection] == nil { collections.append(id.collection) }
                batches[id.collection, default: []].append(opened)
            } catch {
                try await report(error, for: id, result: &result)
                unavailable.insert(id)
            }
        }

        var agreements: [SyncRecordID: SyncAgreement] = [:]
        if let settings = collections.firstIndex(of: .settings) {
            collections.remove(at: settings)
            collections.insert(.settings, at: 0)
        }
        for collection in collections {
            guard let adapter = adapters[collection], let batch = batches[collection] else { continue }
            let merged: SyncMergeResult
            do {
                merged = try await merge(batch, using: adapter)
            } catch {
                for opened in batch {
                    try await report(error, for: opened.id, result: &result)
                    unavailable.insert(opened.id)
                }
                continue
            }
            for opened in batch {
                if merged.retryIDs.contains(opened.id.id) {
                    for error in opened.fileErrors {
                        try await report(error, for: opened.id, result: &result)
                    }
                    unavailable.insert(opened.id)
                } else {
                    agreements[opened.id] = opened.agreement
                    unavailable.remove(opened.id)
                }
            }
        }
        return agreements
    }

    struct OpenedItem {
        let id: SyncRecordID
        let item: SyncIncomingItem
        let agreement: SyncAgreement
        let fileErrors: [SyncEngineError]
    }

    func merge(_ batch: [OpenedItem], using adapter: any SyncCollectionAdapter)
        async throws(SyncEngineError) -> SyncMergeResult {
        try checkCancellation()
        let result: SyncMergeResult
        do { result = try await adapter.merge(batch.map(\.item)) }
        catch { throw .adapter(error) }
        try checkCancellation()
        let retryable = Set(batch.filter { !$0.fileErrors.isEmpty }.map(\.id.id))
        guard result.retryIDs.isSubset(of: retryable) else { throw .adapter(.invalidRecord) }
        return result
    }

    func readItem(_ record: SyncRemoteRecord, id: SyncRecordID, adapter: any SyncCollectionAdapter,
                  info: SyncServerInfo) async throws(SyncEngineError) -> OpenedItem {
        try checkCancellation()
        let envelope: SyncRecordEnvelope
        let digest: Data
        do {
            guard try record.entry.recordID() == id else { throw SyncError.invalidRecord }
            let sealed = try record.sealedRecord()
            if UInt64(sealed.ciphertext.count) > info.maxRecordBytes { throw SyncEngineError.recordTooLarge }
            envelope = try SyncRecordEnvelope(bytes: sync.openRecord(sealed, accountID: keys.accountID,
                dataKeys: keys.dataKeys, collection: id.collection, recordID: id.id))
            digest = try sync.crypto.sha256(envelope.encoded())
        } catch let error as SyncError { throw .record(error) }
        catch let error as SyncEngineError { throw error }
        catch { throw .record(.invalidRecord) }
        let item = SyncIncomingItem(id: id, envelope: envelope)
        let newestChange: Date
        do { newestChange = try await adapter.newestChange(in: item) }
        catch { throw .adapter(error) }
        guard newestChange.timeIntervalSinceReferenceDate.isFinite else { throw .adapter(.invalidRecord) }
        var unavailable: Set<String> = []
        var fileErrors: [SyncEngineError] = []
        for name in envelope.files.keys.sorted() {
            guard let descriptor = envelope.files[name] else { continue }
            do {
                try await ensureFile(descriptor, id: id, name: name, adapter: adapter, info: info)
            } catch {
                switch error {
                case .file, .fileTooLarge, .adapter, .fileDownload, .http(.notFound), .http(.tooLarge):
                    unavailable.insert(name)
                    fileErrors.append(error)
                default:
                    throw error
                }
            }
        }
        let agreement = SyncAgreement(position: record.entry.position, envelopeDigest: digest,
                                      newestChange: newestChange, files: envelope.files)
        let resolved = SyncIncomingItem(id: id, envelope: envelope, unavailableFiles: unavailable)
        return OpenedItem(id: id, item: resolved, agreement: agreement, fileErrors: fileErrors)
    }

    func report(_ error: SyncEngineError, for id: SyncRecordID,
                result: inout SyncPassResult) async throws(SyncEngineError) {
        switch error {
        case .record, .file, .adapter, .fileDownload, .recordTooLarge, .fileTooLarge, .conflictsExhausted,
             .http(.notFound), .http(.tooLarge):
            let issue = SyncRecordIssue(id: id, error: error)
            if !result.issues.contains(issue) {
                result.issues.append(issue)
                onEvent(.recordError(issue))
            }
            if !(await state.snapshot()).needsInventory {
                try await save { $0.needsInventory = true }
            }
        default:
            throw error
        }
    }

    private func push(info: SyncServerInfo, unavailable: Set<SyncRecordID>,
                      result: inout SyncPassResult) async throws(SyncEngineError) {
        for collection in adapters.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let adapter = adapters[collection] else { continue }
            let items: [SyncLocalItem]
            do { items = try await adapter.localItems() }
            catch { throw .adapter(error) }
            var visited: Set<SyncRecordID> = []
            for item in items {
                try checkCancellation()
                let id: SyncRecordID
                do { id = try SyncRecordID(collection: collection, id: item.id) }
                catch { throw .adapter(error) }
                guard visited.insert(id).inserted else { throw .adapter(.invalidRecord) }
                if unavailable.contains(id) { continue }
                do { try await pushItem(item, id: id, adapter: adapter, info: info) }
                catch .http(.libraryClosed) where collection == .libraries {
                    do { try await adapter.relinquishWrites(for: id.id) }
                    catch { throw .adapter(error) }
                    result.librariesChanged = true
                }
                catch { try await report(error, for: id, result: &result) }
            }
            let pending = await state.snapshot().pending
            for (id, write) in pending where id.collection == collection && !visited.contains(id) {
                do {
                    if let current = try await currentItem(id, adapter: adapter) {
                        if !unavailable.contains(id) {
                            try await pushItem(current, id: id, adapter: adapter, info: info)
                        }
                    } else {
                        try await discardPending(write, id: id)
                    }
                }
                catch .http(.libraryClosed) where collection == .libraries {
                    do { try await adapter.relinquishWrites(for: id.id) }
                    catch { throw .adapter(error) }
                    result.librariesChanged = true
                }
                catch { try await report(error, for: id, result: &result) }
            }
        }
    }
}
