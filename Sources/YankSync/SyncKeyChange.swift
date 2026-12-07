// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncKeyChangeProgress: Sendable {
    case pending(SyncKeyChangeStage)
    case recoveryKey(SyncRecoveryPresentation)
    case pairAgain(SyncAccountRetirement)
}

public enum SyncKeyChangeUpdate: Sendable, Equatable {
    case preparing
    case encrypting(completed: Int, total: Int)
    case uploading
    case committing
    case finishing
}

struct SyncRotationSnapshot: Codable, Sendable {
    struct Record: Codable, Sendable {
        let id: SyncRecordID
        let digest: Data
        let newestChange: Date
        let files: [String: SyncFileDescriptor]
    }

    let folder: UUID
    let records: [Record]
    let sourceFiles: Set<Data>
    let obsoleteFiles: Set<Data>

    var fileIDs: Set<Data> { Set(records.flatMap { $0.files.values.map(\.id) }) }

    func directory(in state: SyncState) -> URL {
        Self.root(in: state).appendingPathComponent(folder.uuidString, isDirectory: true)
    }

    static func root(in state: SyncState) -> URL {
        state.stagingDirectory.appendingPathComponent("rotation", isDirectory: true)
    }
}

actor SyncFreezeLease {
    private let client: SyncServerClient
    private let keys: AccountKeys
    private let successor: Data
    private let cancellationRequested: @Sendable () async -> Bool
    private let clock = ContinuousClock()
    private var renewedAt: ContinuousClock.Instant?
    private static let interval: Duration = .seconds(20 * 60)

    init(_ access: SyncAccountAccess, successor: Data, cancellationRequested: @escaping @Sendable () async -> Bool = { false }) {
        client = access.client
        keys = access.keys
        self.successor = successor
        self.cancellationRequested = cancellationRequested
    }

    func renewIfDue() async throws(SyncEngineError) {
        if Task.isCancelled { throw .cancelled }
        if await cancellationRequested() { throw .cancelled }
        if let renewedAt, renewedAt.duration(to: clock.now) < Self.interval { return }
        let start = clock.now
        do { try await client.freeze(keys, successor: successor) }
        catch { throw .http(error) }
        renewedAt = start
    }
}

extension SyncAccountCoordinator {
    public func advanceKeyChange(for accountID: Data) async throws(SyncAccountError) -> SyncKeyChangeProgress {
        try begin()
        defer { end() }
        keyChangeLapseRetried = false
        keyChangeNotReadyRetried = false
        return try await advanceRotation(for: accountID)
    }

    public func changeAccountKey(for accountID: Data,
                                 onProgress: @escaping @Sendable (SyncKeyChangeUpdate) async -> Void = { _ in })
        async throws(SyncAccountError) -> SyncKeyChangeProgress {
        try begin()
        keyChangeRun = accountID
        keyChangeLapseRetried = false
        keyChangeNotReadyRetried = false
        defer {
            keyChangeRun = nil
            end()
        }
        while true {
            let progress: SyncKeyChangeProgress
            do {
                progress = try await advanceRotation(for: accountID, onProgress: onProgress)
            } catch let failure {
                try await finishRequestedKeyChangeCancellation(for: accountID)
                let retryAfter: UInt64?
                switch failure {
                case .http(.rateLimited(let hint)), .engine(.http(.rateLimited(let hint))): retryAfter = hint
                default: throw failure
                }
                guard let retryAfter, retryAfter <= Self.maximumAutomaticRetry else { throw failure }
                for _ in 0..<max(1, Int(retryAfter)) {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch {
                        try await finishRequestedKeyChangeCancellation(for: accountID)
                        throw .cancelled
                    }
                    try await finishRequestedKeyChangeCancellation(for: accountID)
                }
                continue
            }
            try await finishRequestedKeyChangeCancellation(for: accountID)
            if case .pending = progress { continue }
            return progress
        }
    }

    public func canCancelKeyChange(for accountID: Data) async throws(SyncAccountError) -> Bool {
        guard journal.active?.id == accountID, !keyChangeCommitting else { return false }
        let snapshot = await (try state(for: accountID)).snapshot()
        return journal.active?.id == accountID && !keyChangeCommitting && snapshot.retirement == nil
            && snapshot.keyChange?.canAbandon != false
    }

    public func cancelKeyChange(for accountID: Data) async throws(SyncAccountError) {
        guard journal.active?.id == accountID else { throw .noActiveAccount }
        guard !keyChangeCommitting else { throw .accountOperationPending }
        if keyChangeRun == accountID {
            let snapshot = await (try state(for: accountID)).snapshot()
            guard !keyChangeCommitting, snapshot.retirement == nil, snapshot.keyChange?.canAbandon != false else {
                throw .accountOperationPending
            }
            if keyChangeRun == accountID {
                let result = await withCheckedContinuation { keyChangeCancelWaiters.append($0) }
                try result.get()
                return
            }
        }
        try begin()
        defer { end() }
        try await abandonKeyChange(for: accountID)
    }

    private func finishRequestedKeyChangeCancellation(for accountID: Data) async throws(SyncAccountError) {
        guard !keyChangeCancelWaiters.isEmpty else { return }
        let result: Result<Void, SyncAccountError>
        do {
            try await abandonKeyChange(for: accountID)
            result = .success(())
        } catch { result = .failure(error) }
        let waiters = keyChangeCancelWaiters
        keyChangeCancelWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: result) }
        try result.get()
        throw .cancelled
    }

    private func abandonKeyChange(for accountID: Data) async throws(SyncAccountError) {
        guard journal.active?.id == accountID else { throw .noActiveAccount }
        let state = try state(for: accountID)
        let snapshot = await state.snapshot()
        guard snapshot.retirement == nil else { throw .accountOperationPending }
        guard let pending = snapshot.keyChange else { return }
        guard pending.canAbandon else { throw .accountOperationPending }
        guard await state.acquireEngine() else { throw .busy }
        do {
            try await abandonRotation(pending, in: state)
            await state.releaseEngine()
        } catch {
            await state.releaseEngine()
            throw .wrap(error)
        }
    }

    private func abandonRotation(_ pending: SyncPendingKeyChange, in state: SyncState) async throws {
        if pending.stage != .abandoning {
            let abandoning = try SyncPendingKeyChange(successorID: pending.successorID,
                snapshotPosition: pending.snapshotPosition, stage: .abandoning)
            try await state.setPendingKeyChange(abandoning)
        }
        let folder = SyncRotationSnapshot.root(in: state)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try removeAccountState(for: pending.successorID)
        try await vault.delete(for: pending.successorID)
        try await grants.delete(for: pending.successorID)
        try await state.update {
            $0.keyChange = nil
            $0.rotationSnapshot = nil
        }
    }

    private static var maximumAutomaticRetry: UInt64 { 60 }

    private func advanceRotation(for accountID: Data,
                                 onProgress: @escaping @Sendable (SyncKeyChangeUpdate) async -> Void = { _ in })
        async throws(SyncAccountError) -> SyncKeyChangeProgress {
        do {
            guard !Task.isCancelled else { throw SyncAccountError.cancelled }
            guard journal.joining == nil, incomingPairing == nil, outgoingPairing == nil else {
                throw SyncAccountError.accountOperationPending
            }
            try await finishRetirement()
            let old = try await activeAccess()
            guard old.keys.accountID == accountID else {
                guard journal.lastKeyChangeFrom == accountID, journal.recoveryUnconfirmed else {
                    throw SyncAccountError.noActiveAccount
                }
                try await releaseSharedLibraries()
                return try await .recoveryKey(presentation(old))
            }
            guard await old.state.acquireEngine() else { throw SyncAccountError.busy }
            do {
                let result = try await rotationStep(old, onProgress: onProgress)
                await old.state.releaseEngine()
                return result
            } catch {
                await old.state.releaseEngine()
                throw error
            }
        } catch { throw .wrap(error) }
    }

    private var keyChangeCancellationRequested: Bool { !keyChangeCancelWaiters.isEmpty }

    private func rotationStep(_ old: SyncAccountAccess,
                              onProgress: @escaping @Sendable (SyncKeyChangeUpdate) async -> Void)
        async throws -> SyncKeyChangeProgress {
        if let name = await old.state.snapshot().devices?[deviceID]?.name.value {
            await old.client.rememberDeviceName(name)
        }
        let pending = await old.state.pendingKeyChange
        if let pending, pending.stage == .abandoning {
            try await abandonRotation(pending, in: old.state)
            throw SyncAccountError.cancelled
        }
        if pending?.stage == .lost, let retired = await old.state.retirement {
            guard let pending else { throw SyncAccountError.invalidConfiguration }
            return try await dropRotation(pending, old: old, retirement: retired)
        }
        if let retired = await old.state.retirement, pending == nil { return .pairAgain(retired) }
        let pendingSeed: Data?
        if let pending { pendingSeed = try await vault.load(for: pending.successorID) }
        else { pendingSeed = nil }
        guard let pending, let pendingSeed else {
            guard pending == nil || pending?.stage == .prepared else { throw SyncAccountError.missingSeed }
            await onProgress(.preparing)
            guard !keyChangeCancellationRequested else { throw SyncAccountError.cancelled }
            let seed = try sync.makeSeed()
            let newKeys = try sync.accountKeys(seed: seed)
            try await checkpoint(old, successorID: newKeys.accountID, at: .prepared)
            try await vault.store(seed, for: newKeys.accountID)
            return .pending(.prepared)
        }
        let successor = try await access(to: .init(id: pending.successorID, address: old.account.address), seed: pendingSeed)
        let lease = SyncFreezeLease(old, successor: pending.successorID,
                                    cancellationRequested: { await self.keyChangeCancellationRequested })
        do {
            switch pending.stage {
            case .prepared:
                try await lease.renewIfDue()
                try await checkpoint(old, pending, at: .frozen)
                return .pending(.frozen)
            case .frozen:
                await onProgress(.preparing)
                try await lease.renewIfDue()
                let engine = try SyncEngine(client: old.client, keys: old.keys, sync: sync, state: old.state,
                                            adapters: adapters + [old.devices])
                let result = try await engine.performOnce(mode: .rotation, freeze: lease)
                if let retirement = result.retirement {
                    return try await dropRotation(pending, old: old, retirement: retirement)
                }
                try ensureComplete(result)
                let snapshot = try await engine.captureRotation(to: successor.keys, freeze: lease) { completed, total in
                    await onProgress(.encrypting(completed: completed, total: total))
                }
                let saved = try SyncPendingKeyChange(successorID: pending.successorID,
                                                     snapshotPosition: await old.state.bookmark, stage: .snapshotSaved)
                try await old.state.update {
                    $0.keyChange = saved
                    $0.rotationSnapshot = snapshot
                }
                return .pending(.snapshotSaved)
            case .snapshotSaved:
                await onProgress(.uploading)
                try await lease.renewIfDue()
                guard let name = await grantName(old) else { throw SyncAccountError.invalidConfiguration }
                try await successor.client.createAccount(successor.keys, name: name, enrollment: .predecessor(old.keys))
                try await checkpoint(old, pending, at: .successorCreated)
                return .pending(.successorCreated)
            case .successorCreated:
                await onProgress(.uploading)
                try await lease.renewIfDue()
                try await uploadRotation(old: old, successor: successor, freeze: lease)
                try await checkpoint(old, pending, at: .snapshotUploaded)
                return .pending(.snapshotUploaded)
            case .snapshotUploaded:
                guard let position = pending.snapshotPosition else { throw SyncError.invalidRecord }
                guard !keyChangeCancellationRequested else { throw SyncAccountError.cancelled }
                keyChangeCommitting = true
                defer { keyChangeCommitting = false }
                if pending.moveRequested == false {
                    try await lease.renewIfDue()
                    try await checkpoint(old, successorID: pending.successorID, position: position,
                                         at: .snapshotUploaded, moveRequested: true)
                }
                await onProgress(.committing)
                let stage = try await moveRotation(pending, old: old, successor: successor, at: position)
                return .pending(stage)
            case .moved, .awaitingRecoveryConfirmation:
                await onProgress(.finishing)
                return try await activateRotation(old: old, successor: successor)
            case .abandoning, .lost:
                throw SyncError.invalidRecord
            }
        } catch {
            guard pending.stage != .moved, pending.stage != .awaitingRecoveryConfirmation else { throw error }
            switch SyncAccountError.wrap(error) {
            case .http(.moved(let target)), .engine(.http(.moved(let target))):
                if let finished = try await finishedMove(target, old: old, successor: successor, pending: pending) {
                    return finished
                }
                return try await dropRotation(pending, old: old, retirement: .moved(successor: target))
            case .http(.accountUnknown), .http(.forbidden), .engine(.http(.accountUnknown)), .engine(.http(.forbidden)):
                let lapsedFreeze: Bool
                switch SyncAccountError.wrap(error) {
                case .http(.forbidden), .engine(.http(.forbidden)): lapsedFreeze = true
                default: lapsedFreeze = false
                }
                do { try await old.client.freeze(old.keys, successor: pending.successorID) }
                catch SyncHTTPError.moved(let target) {
                    if let finished = try await finishedMove(target, old: old, successor: successor, pending: pending) {
                        return finished
                    }
                    return try await dropRotation(pending, old: old, retirement: .moved(successor: target))
                } catch SyncHTTPError.accountUnknown {
                    if let finished = try await finishedMove(successor.keys.accountID, old: old, successor: successor,
                                                            pending: pending) {
                        return finished
                    }
                    return try await dropRotation(pending, old: old, retirement: .unknown)
                } catch { throw error }
                if pending.stage == .successorCreated || pending.stage == .snapshotUploaded {
                    do { _ = try await successor.client.changes(successor.keys, after: 0, limit: 1) }
                    catch SyncHTTPError.accountUnknown {
                        try await successor.state.update {
                            $0.records = [:]
                            $0.rotationFiles = nil
                        }
                        try await checkpoint(old, pending, at: .snapshotSaved)
                        return .pending(.snapshotSaved)
                    } catch { throw error }
                }
                if lapsedFreeze, pending.stage == .snapshotUploaded {
                    if keyChangeLapseRetried { throw error }
                    keyChangeLapseRetried = true
                    return .pending(.snapshotUploaded)
                }
                throw error
            default:
                throw error
            }
        }
    }

    private func moveRotation(_ pending: SyncPendingKeyChange, old: SyncAccountAccess, successor: SyncAccountAccess,
                              at position: UInt64) async throws -> SyncKeyChangeStage {
        while true {
            do {
                try await old.client.move(old.keys, to: pending.successorID, at: position)
                break
            } catch SyncHTTPError.notReady {
                if keyChangeNotReadyRetried { throw SyncHTTPError.notReady }
                keyChangeNotReadyRetried = true
                try await successor.state.update {
                    $0.records = [:]
                    $0.rotationFiles = nil
                }
                try await checkpoint(old, pending, at: .successorCreated)
                return .successorCreated
            } catch SyncHTTPError.moveConflict {
                try await checkpoint(old, pending, at: .frozen)
                try await old.client.freeze(old.keys, successor: pending.successorID)
                return .frozen
            } catch { throw error }
        }
        try await checkpoint(old, pending, at: .moved)
        return .moved
    }

    private func moveCommitted(_ old: SyncAccountAccess, successor: Data) async -> Bool {
        guard let stored = await old.state.pendingKeyChange else { return false }
        return stored.successorID == successor && stored.stage == .snapshotUploaded && stored.moveRequested == true
    }

    private func finishedMove(_ target: Data?, old: SyncAccountAccess, successor: SyncAccountAccess,
                              pending: SyncPendingKeyChange) async throws -> SyncKeyChangeProgress? {
        guard target == successor.keys.accountID, await moveCommitted(old, successor: successor.keys.accountID) else {
            return nil
        }
        // A 410 naming this successor confirms the move. A later marker failure must not drop the seed.
        do { try await checkMarker(successor.keys, client: successor.client) }
        catch SyncAccountError.noAccountForRecoveryKey {} catch { throw error }
        try await checkpoint(old, pending, at: .moved)
        return .pending(.moved)
    }

    private func checkpoint(_ access: SyncAccountAccess, _ pending: SyncPendingKeyChange,
                            at stage: SyncKeyChangeStage) async throws(SyncError) {
        try await checkpoint(access, successorID: pending.successorID, position: pending.snapshotPosition, at: stage)
    }

    private func checkpoint(_ access: SyncAccountAccess, successorID: Data, position: UInt64? = nil,
                            at stage: SyncKeyChangeStage, moveRequested: Bool? = nil) async throws(SyncError) {
        let change = try SyncPendingKeyChange(successorID: successorID, snapshotPosition: position, stage: stage,
                                               moveRequested: stage == .snapshotUploaded ? moveRequested ?? false : nil)
        try await access.state.setPendingKeyChange(change)
    }

    private func dropRotation(_ pending: SyncPendingKeyChange, old: SyncAccountAccess, retirement: SyncAccountRetirement)
        async throws -> SyncKeyChangeProgress {
        let lost = try SyncPendingKeyChange(successorID: pending.successorID, snapshotPosition: pending.snapshotPosition,
                                           stage: .lost)
        try await old.state.update {
            $0.retirement = retirement
            $0.keyChange = lost
        }
        try await vault.delete(for: pending.successorID)
        try await grants.delete(for: pending.successorID)
        let successorState = try state(for: pending.successorID)
        try await successorState.markRetired(.unknown)
        try await successorState.clearRetiredData()
        let folder = SyncRotationSnapshot.root(in: old.state)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try await old.state.update {
            $0.keyChange = nil
            $0.rotationSnapshot = nil
        }
        return .pairAgain(retirement)
    }

    private func grantName(_ access: SyncAccountAccess) async -> String? {
        if let name = await access.state.snapshot().devices?[deviceID]?.name.value, validDeviceName(name) {
            return name
        }
        if let name = await access.client.deviceName(), validDeviceName(name) { return name }
        return nil
    }

    private func uploadRotation(old: SyncAccountAccess, successor: SyncAccountAccess, freeze: SyncFreezeLease)
        async throws {
        guard let snapshot = await old.state.snapshot().rotationSnapshot else { throw SyncError.invalidRecord }
        let folder = snapshot.directory(in: old.state)
        let files = folder.appendingPathComponent("files", isDirectory: true)
        var transferred = await successor.state.snapshot().rotationFiles ?? []
        let sourceFiles = snapshot.sourceFiles.subtracting(transferred).sorted { $0.lexicographicallyPrecedes($1) }
        let batchSize = 64
        for start in stride(from: 0, to: sourceFiles.count, by: batchSize) {
            try await freeze.renewIfDue()
            let batch = Array(sourceFiles[start..<min(start + batchSize, sourceFiles.count)])
            do {
                let response = try await old.client.copyFiles(batch, from: old.keys, to: successor.keys.accountID)
                guard Set(response).isSubset(of: batch) else { throw SyncHTTPError.invalidResponse }
                let copied = Set(response)
                transferred.formUnion(copied)
                try await successor.state.update { $0.rotationFiles = ($0.rotationFiles ?? []).union(copied) }
            } catch SyncHTTPError.notFound {} catch { throw error }
        }
        for id in snapshot.fileIDs.subtracting(transferred).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            try await freeze.renewIfDue()
            try await successor.client.putFile(successor.keys, id: id, from: files.appendingPathComponent(Wire.hex(id)))
            try await successor.state.update { $0.rotationFiles = ($0.rotationFiles ?? []).union([id]) }
        }
        let records = folder.appendingPathComponent("records", isDirectory: true)
        for record in snapshot.records {
            if record.id.collection == .libraries { continue }
            if await successor.state.agreement(for: record.id)?.envelopeDigest == record.digest { continue }
            try await freeze.renewIfDue()
            let sealed = try readSnapshotRecord(record.id, in: records)
            let position = try await writeSnapshotRecord(record.id, sealed: sealed, to: successor)
            let agreement = SyncAgreement(position: position, envelopeDigest: record.digest,
                                          newestChange: record.newestChange, files: record.files)
            try await successor.state.update { $0.records[record.id] = .init(agreement: agreement) }
        }
        let obsolete = snapshot.obsoleteFiles.intersection(await successor.state.snapshot().rotationFiles ?? [])
        for id in obsolete.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            try await freeze.renewIfDue()
            do { try await successor.client.deleteFile(successor.keys, id: id) }
            catch SyncHTTPError.notFound {} catch { throw error }
            try await successor.state.update { $0.rotationFiles?.remove(id) }
        }
        try await freeze.renewIfDue()
        try await registerInboxKey(successor)
        try await writeMarker(successor)
    }

    private func writeSnapshotRecord(_ id: SyncRecordID, sealed: SealedSyncRecord, to access: SyncAccountAccess)
        async throws -> UInt64 {
        var position: UInt64?
        for _ in 0..<3 {
            do { return try await access.client.putRecord(access.keys, id, record: sealed, basedOn: position) }
            catch SyncHTTPError.conflict(let current) {
                guard let current else {
                    position = nil
                    continue
                }
                guard try current.entry.recordID() == id, current.entry.position > 0 else {
                    throw SyncHTTPError.invalidResponse
                }
                let existing = try current.sealedRecord()
                if existing.writeSalt == sealed.writeSalt, existing.ciphertext == sealed.ciphertext {
                    return current.entry.position
                }
                position = current.entry.position
            } catch { throw error }
        }
        throw SyncEngineError.conflictsExhausted
    }

    private func activateRotation(old: SyncAccountAccess, successor: SyncAccountAccess) async throws
        -> SyncKeyChangeProgress {
        guard let snapshot = await old.state.snapshot().rotationSnapshot else { throw SyncError.invalidRecord }
        let folder = snapshot.directory(in: old.state).appendingPathComponent("records", isDirectory: true)
        let byCollection = Dictionary(uniqueKeysWithValues: (adapters + [successor.devices]).map { ($0.collection, $0) })
        for record in snapshot.records {
            if record.id.collection == .libraries { continue }
            guard let adapter = byCollection[record.id.collection],
                  let agreement = await successor.state.agreement(for: record.id) else { throw SyncError.invalidRecord }
            let sealed = try readSnapshotRecord(record.id, in: folder)
            let envelope = try SyncRecordEnvelope(bytes: sync.openRecord(sealed, accountID: successor.keys.accountID,
                dataKey: successor.keys.dataKey, collection: record.id.collection, recordID: record.id.id))
            let incoming = SyncIncomingItem(id: record.id, envelope: envelope)
            if record.id.collection == .devices {
                let merged = try await adapter.merge([incoming])
                guard merged.retryIDs.isEmpty else { throw SyncError.invalidRecord }
            }
            try await adapter.acknowledge(incoming, at: agreement.position)
            let receipt = SyncAcceptedWrite(position: agreement.position, envelopeDigest: agreement.envelopeDigest,
                                            newestChange: agreement.newestChange)
            try await successor.state.update { $0.records[record.id]?.acceptedWrite = receipt }
        }
        try await releaseSharedLibraries()
        try await successor.state.update { $0.rotationFiles = nil }
        try await establishRecovery(successor)
        try await old.state.markRetired(.moved(successor: successor.keys.accountID))
        let result = try await presentation(successor)
        try await install(successor, recoveryUnconfirmed: true)
        return .recoveryKey(result)
    }

    func releaseSharedLibraries() async throws(SyncError) {
        try await libraryAdapter?.releaseAfterAccountSuccession()
    }

    private func readSnapshotRecord(_ id: SyncRecordID, in folder: URL) throws -> SealedSyncRecord {
        let file = folder.appendingPathComponent(id.collection.rawValue).appendingPathComponent(Wire.hex(id.id))
        let bytes = try Data(contentsOf: file)
        guard bytes.count > Wire.keySize else { throw SyncError.invalidRecord }
        return SealedSyncRecord(writeSalt: Data(bytes.prefix(Wire.keySize)),
                                ciphertext: Data(bytes.dropFirst(Wire.keySize)))
    }
}
