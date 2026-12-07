// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncAccountCoordinator {
    static func markerID() throws(SyncError) -> SyncRecordID {
        try SyncRecordID(collection: .account, id: Data(repeating: 0, count: Wire.idSize))
    }

    func checkMarker(_ keys: AccountKeys, client: SyncServerClient, resumedJoin: Bool = false)
        async throws(SyncAccountError) {
        do {
            let id = try Self.markerID()
            let record = try await client.getRecord(keys, id)
            try openMarker(record, keys: keys, id: id)
        } catch SyncHTTPError.moved(let successor) where resumedJoin {
            throw .needsPairingAgain(.moved(successor: successor))
        } catch SyncHTTPError.accountUnknown where resumedJoin {
            throw .needsPairingAgain(.unknown)
        } catch SyncHTTPError.accountUnknown, SyncHTTPError.invalidGrant, SyncHTTPError.notFound,
                SyncHTTPError.moved, SyncHTTPError.invalidResponse {
            throw .noAccountForRecoveryKey
        } catch is SyncError {
            throw .noAccountForRecoveryKey
        } catch { throw .wrap(error) }
    }

    func openMarker(_ record: SyncRemoteRecord, keys: AccountKeys, id: SyncRecordID) throws(SyncError) {
        guard try record.entry.recordID() == id, record.entry.position > 0 else { throw .invalidRecord }
        let bytes = try sync.openRecord(record.sealedRecord(), accountID: keys.accountID, dataKeys: keys.dataKeys,
                                        collection: id.collection, recordID: id.id)
        do {
            let marker = try JSONDecoder().decode(AccountMarker.self, from: bytes)
            guard marker.v == Wire.version else { throw SyncError.invalidVersion }
        } catch { throw .invalidRecord }
    }

    func writeMarker(_ access: SyncAccountAccess) async throws {
        let id = try Self.markerID()
        let json = try JSONEncoder().encode(AccountMarker(v: Wire.version))
        let sealed = try sync.sealRecord(json, accountID: access.keys.accountID, dataKey: access.keys.dataKey,
                                         collection: id.collection, recordID: id.id)
        do { _ = try await access.client.putRecord(access.keys, id, record: sealed, basedOn: nil) }
        catch SyncHTTPError.conflict(let current) {
            guard let current else { throw SyncHTTPError.invalidResponse }
            try openMarker(current, keys: access.keys, id: id)
        } catch { throw error }
    }

    func completeJoin(markerAlreadyVerified: Bool = false) async throws(SyncAccountError) -> Data {
        guard let pending = journal.joining else { throw .pairingNotStarted }
        do {
            if pending.stage == .abandoned { try await finishAbandonedJoin(pending) }
            let access: SyncAccountAccess
            do { access = try await self.access(to: pending.account) }
            catch .missingSeed where pending.requestHash != nil {
                try save {
                    $0.joining = nil
                    $0.pairing = nil
                }
                incomingPairing = nil
                throw SyncAccountError.pairingAbandoned
            } catch { throw error }
            if await access.client.deviceName() == nil {
                await access.client.rememberDeviceName(pending.profile.name)
            }
            if !markerAlreadyVerified { try await checkMarker(access.keys, client: access.client, resumedJoin: true) }
            let old = journal.active
            if pending.stage == .verified {
                if let old {
                    let oldState = try state(for: old.id)
                    guard await oldState.retirement != nil, old.id != access.keys.accountID else {
                        throw SyncAccountError.accountOperationPending
                    }
                    guard await oldState.acquireEngine() else { throw SyncAccountError.busy }
                    do {
                        let devices = SyncDevices(state: access.state, deviceID: deviceID, predecessor: oldState,
                                                  newProfile: pending.profile)
                        let engine = try SyncEngine(client: access.client, keys: access.keys, sync: sync,
                                                    state: access.state, adapters: adapters + [devices])
                        try await engine.rebase(from: oldState)
                        await oldState.releaseEngine()
                    } catch {
                        await oldState.releaseEngine()
                        throw error
                    }
                }
                try save { $0.joining?.stage = .rebased }
            }
            if journal.joining?.stage == .rebased {
                let oldState = try old.map { try state(for: $0.id) }
                try await register(pending, access: access, predecessor: oldState)
                try save { $0.joining?.stage = .registered }
            }
            if old != nil {
                let engine = try SyncEngine(client: access.client, keys: access.keys, sync: sync,
                                            state: access.state, adapters: adapters + [access.devices])
                try ensureComplete(try await engine.syncOnce())
            }
            try await registerInboxKey(access)
            try await install(access, recoveryUnconfirmed: false, pairingCompleted: pending.requestHash != nil)
            return access.keys.accountID
        } catch {
            let typed = SyncAccountError.wrap(error)
            let reported = Self.retirementReported(by: typed)
            let markerLost: SyncAccountRetirement? = typed == .noAccountForRecoveryKey ? .unknown : nil
            guard let retirement = reported ?? markerLost,
                  let committing = journal.joining, committing.stage != .abandoned else { throw typed }
            do {
                let state = try state(for: committing.account.id)
                try await state.markRetired(retirement)
                if committing.stage == .registered {
                    let access = try await access(to: committing.account)
                    try await install(access, recoveryUnconfirmed: false)
                    throw SyncAccountError.needsPairingAgain(retirement)
                }
                try save { $0.joining?.stage = .abandoned }
                try await finishAbandonedJoin(committing)
            } catch { throw .wrap(error) }
        }
    }

    private func finishAbandonedJoin(_ pending: SyncAccountJournal.Join) async throws -> Never {
        let state = try state(for: pending.account.id)
        guard let retired = await state.retirement else { throw SyncError.invalidRecord }
        try await state.clearRetiredData()
        try await vault.delete(for: pending.account.id)
        try await grants.delete(for: pending.account.id)
        try save {
            $0.joining = nil
            $0.pairing = nil
        }
        incomingPairing = nil
        throw SyncAccountError.needsPairingAgain(retired)
    }

    static func retirementReported(by error: SyncAccountError) -> SyncAccountRetirement? {
        switch error {
        case .needsPairingAgain(let retirement): retirement
        case .http(.moved(let successor)), .engine(.http(.moved(let successor))): .moved(successor: successor)
        case .http(.accountUnknown), .engine(.http(.accountUnknown)),
             .http(.deviceNotApproved), .engine(.http(.deviceNotApproved)): .unknown
        default: nil
        }
    }

    func ensureComplete(_ result: SyncPassResult) throws(SyncAccountError) {
        if let retirement = result.retirement { throw .needsPairingAgain(retirement) }
        if result.frozen { throw .http(.frozen) }
        if !result.issues.isEmpty { throw .incompleteSync(result.issues) }
    }
}

private struct AccountMarker: Codable {
    let v: UInt8
}
