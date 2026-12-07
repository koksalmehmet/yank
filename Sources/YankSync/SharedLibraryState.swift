// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct VerifiedLibraryHistory {
    struct Rotation: Hashable {
        let checkpoint: LibraryCheckpoint
        let parentR: String
    }

    var boxes: [Rotation: Data] = [:]
    var activations: Set<Rotation> = []

    func walk(from start: LibraryMembership) throws(SyncAccountError) -> [Rotation] {
        let active = boxes.keys.filter { activations.contains($0) }
        var byEpoch: [UInt64: Rotation] = [:]
        var byParent: [String: Rotation] = [:]
        for rotation in active {
            let checkpoint = rotation.checkpoint
            guard byEpoch[checkpoint.epoch] == nil || byEpoch[checkpoint.epoch] == rotation,
                  byParent[rotation.parentR] == nil || byParent[rotation.parentR] == rotation,
                  !((start.abandoned ?? []).contains(checkpoint.r)) else { throw .libraryHistoryConflict }
            byEpoch[checkpoint.epoch] = rotation
            byParent[rotation.parentR] = rotation
            if checkpoint.epoch == start.epoch,
               checkpoint != start.checkpoint || boxes[rotation].map(Wire.base64URL) != start.key {
                throw .libraryHistoryConflict
            }
        }
        var previous = start.checkpoint
        let ordered = active.filter { $0.checkpoint.epoch > start.epoch }
            .sorted { $0.checkpoint.epoch < $1.checkpoint.epoch }
        for rotation in ordered {
            guard rotation.parentR == previous.r, rotation.checkpoint.follows(previous) else {
                throw .libraryHistoryConflict
            }
            previous = rotation.checkpoint
        }
        return ordered
    }
}

extension SyncAccountAccess {
    var libraryAccount: String { "\(client.address.text)/\(keys.accountHeader)" }
}

struct LoadedLibraryRecord {
    var membership: LibraryMembership
    let synced: LibraryMembership?
    let position: UInt64?
    var rejoining = false
}

extension SyncAccountCoordinator {
    func loadLibraryRecord(libraryID: Data, access: SyncAccountAccess, readOnly: Bool = false)
        async throws(SyncAccountError) -> LoadedLibraryRecord {
        let local = try localLibraryRecord(libraryID: libraryID, access: access)
        let paused = journal.libraryRecords?[access.libraryAccount]?[libraryID]?.paused == true
        guard let (synced, position) = try await syncedLibraryRecord(libraryID: libraryID, access: access) else {
            guard !paused else { throw .libraryHistoryConflict }
            guard let local else { throw .libraryUnverified }
            return LoadedLibraryRecord(membership: local, synced: nil, position: nil)
        }
        guard let local else {
            let membership: LibraryMembership
            do {
                membership = try synced.merging(synced)
            } catch {
                try saveLocalLibrary(synced, libraryID: libraryID, access: access)
                try pauseLibrary(libraryID: libraryID, access: access)
                throw .libraryHistoryConflict
            }
            try saveLocalLibrary(membership, libraryID: libraryID, access: access)
            return LoadedLibraryRecord(membership: membership, synced: synced, position: position)
        }
        if let join = synced.join, synced.isRejoin(after: local) {
            return LoadedLibraryRecord(membership: synced.startingAtJoin(join), synced: synced,
                                       position: position, rejoining: true)
        }
        guard !paused else { throw .libraryHistoryConflict }
        let differentInvite = synced.join != nil && local.join != nil && synced.join?.inviteId != local.join?.inviteId
        if synced.epoch < local.epoch || differentInvite {
            guard readOnly else { throw .libraryRollback }
            return LoadedLibraryRecord(membership: local, synced: synced, position: position)
        }
        do throws(SyncAccountError) {
            guard local.owner == synced.owner, local.o == synced.o else { throw .libraryHistoryConflict }
            if synced.epoch > local.epoch {
                let history = try await verifiedLibraryHistory(libraryID: libraryID, record: local, access: access)
                let walk = try history.walk(from: local)
                guard let step = walk.first(where: { $0.checkpoint == synced.checkpoint }),
                      history.boxes[step].map(Wire.base64URL) == synced.key else { throw .libraryUnverified }
                if let pending = local.pending, pending.activate, pending.epoch <= synced.epoch,
                   !walk.contains(where: { $0.checkpoint == pending.checkpoint && $0.parentR == pending.parentR }) {
                    throw .libraryHistoryConflict
                }
            }
            let merged: LibraryMembership
            do throws(SyncAccountError) { merged = try local.merging(synced) }
            catch { throw .libraryHistoryConflict }
            if let committed = journal.libraryRecords?[access.libraryAccount]?[libraryID]?.committedR,
               merged.epoch == local.epoch, merged.pending?.r != committed {
                throw .libraryUnverified
            }
            return LoadedLibraryRecord(membership: merged, synced: synced, position: position)
        } catch .libraryHistoryConflict {
            try pauseLibrary(libraryID: libraryID, access: access)
            throw .libraryHistoryConflict
        }
    }

    private func syncedLibraryRecord(libraryID: Data, access: SyncAccountAccess)
        async throws(SyncAccountError) -> (LibraryMembership, UInt64)? {
        let id = try libraryRecordID(libraryID)
        let remote: SyncRemoteRecord
        do {
            remote = try await performServerCall(access) { try await access.client.getRecord(access.keys, id) }
        } catch .http(.notFound) {
            return nil
        } catch { throw error }
        do {
            let membership = try decodeLibraryRecord(remote.sealedRecord(), libraryID: libraryID, access: access)
            return (membership, remote.entry.position)
        } catch { throw .crypto(error) }
    }

    @discardableResult
    func writeLibraryRecord(_ loaded: LoadedLibraryRecord, libraryID: Data,
                            access: SyncAccountAccess) async throws(SyncAccountError) -> LoadedLibraryRecord {
        let next = loaded.membership
        var position = loaded.position
        if next != loaded.synced {
            let id = try libraryRecordID(libraryID)
            let sealed: SealedSyncRecord
            do { sealed = try sealLibraryRecord(next, libraryID: libraryID, access: access) }
            catch { throw .crypto(error) }
            do {
                position = try await performServerCall(access) {
                    try await access.client.putRecord(access.keys, id, record: sealed, basedOn: loaded.position)
                }
            } catch .http(.conflict) {
                throw .libraryConflict
            } catch { throw error }
        }
        try saveLocalLibrary(next, libraryID: libraryID, access: access, rejoining: loaded.rejoining)
        return LoadedLibraryRecord(membership: next, synced: next, position: position)
    }

    func saveLocalLibrary(_ record: LibraryMembership, libraryID: Data,
                          access: SyncAccountAccess, rejoining: Bool = false) throws(SyncAccountError) {
        let old = journal.libraryRecords?[access.libraryAccount]?[libraryID]
        if let old {
            guard old.accepted.epoch <= record.epoch else { throw .libraryRollback }
            guard let current = try localLibraryRecord(libraryID: libraryID, access: access) else { throw .libraryUnverified }
            if rejoining {
                guard record.isRejoin(after: current) else { throw .libraryRollback }
            } else {
                guard old.paused != true else { throw .libraryHistoryConflict }
                guard old.accepted.epoch != record.epoch || old.accepted == record.checkpoint else {
                    try pauseLibrary(libraryID: libraryID, access: access)
                    throw .libraryHistoryConflict
                }
                if current == record { return }
            }
        }
        let sealed: SealedSyncRecord
        do { sealed = try sealLibraryRecord(record, libraryID: libraryID, access: access) }
        catch { throw .crypto(error) }
        try save {
            var accounts = $0.libraryRecords ?? [:]
            accounts[access.libraryAccount, default: [:]][libraryID] =
                LocalLibraryRecord(accepted: record.checkpoint, salt: sealed.writeSalt, ciphertext: sealed.ciphertext,
                                   committedR: record.pending?.r == old?.committedR ? old?.committedR : nil)
            $0.libraryRecords = accounts
        }
    }

    func rememberCommittedLibraryRotation(_ r: String, libraryID: Data,
                                           access: SyncAccountAccess) throws(SyncAccountError) {
        guard journal.libraryRecords?[access.libraryAccount]?[libraryID]?.committedR != r else { return }
        try save { $0.libraryRecords?[access.libraryAccount]?[libraryID]?.committedR = r }
    }

    func pauseLibrary(libraryID: Data, access: SyncAccountAccess) throws(SyncAccountError) {
        guard journal.libraryRecords?[access.libraryAccount]?[libraryID]?.paused != true else { return }
        try save { $0.libraryRecords?[access.libraryAccount]?[libraryID]?.paused = true }
    }

    func forgetLocalLibrary(libraryID: Data, access: SyncAccountAccess) throws(SyncAccountError) {
        guard journal.libraryRecords?[access.libraryAccount]?[libraryID] != nil else { return }
        try save { $0.libraryRecords?[access.libraryAccount]?.removeValue(forKey: libraryID) }
    }

    func prepareLibraryJoin(_ invited: LibraryMembership, libraryID: Data, access: SyncAccountAccess)
        async throws(SyncAccountError) -> LoadedLibraryRecord {
        let current = try localLibraryRecord(libraryID: libraryID, access: access)
        let rejoining = if let current { try checkLibraryInviteAnchor(invited, against: current) } else { false }
        if !rejoining, journal.libraryRecords?[access.libraryAccount]?[libraryID]?.paused == true {
            throw .libraryHistoryConflict
        }
        let remote = try await syncedLibraryRecord(libraryID: libraryID, access: access)
        if let (synced, _) = remote {
            _ = try checkLibraryInviteAnchor(invited, against: synced)
        }
        return LoadedLibraryRecord(membership: invited, synced: remote?.0, position: remote?.1, rejoining: rejoining)
    }

    private func checkLibraryInviteAnchor(_ invited: LibraryMembership, against current: LibraryMembership)
        throws(SyncAccountError) -> Bool {
        guard current.owner == invited.owner, current.o == invited.o else { throw .libraryHistoryConflict }
        if invited.isRejoin(after: current) { return true }
        guard invited.epoch >= current.epoch else { throw .libraryRollback }
        guard invited.join == current.join, invited.checkpoint == current.checkpoint, invited.key == current.key else {
            throw .libraryHistoryConflict
        }
        return false
    }

    private func localLibraryRecord(libraryID: Data, access: SyncAccountAccess) throws(SyncAccountError) -> LibraryMembership? {
        guard let saved = journal.libraryRecords?[access.libraryAccount]?[libraryID] else { return nil }
        let record: LibraryMembership
        do {
            record = try decodeLibraryRecord(SealedSyncRecord(writeSalt: saved.salt, ciphertext: saved.ciphertext),
                                             libraryID: libraryID, access: access)
        } catch { throw .crypto(error) }
        guard record.checkpoint == saved.accepted else { throw .libraryHistoryConflict }
        return record
    }

    private func libraryRecordID(_ libraryID: Data) throws(SyncAccountError) -> SyncRecordID {
        do { return try SyncRecordID(collection: .libraries, id: libraryID) }
        catch { throw .crypto(error) }
    }

    private func sealLibraryRecord(_ record: LibraryMembership, libraryID: Data,
                                   access: SyncAccountAccess) throws(SyncError) -> SealedSyncRecord {
        try sync.sealRecord(record.encoded(), accountID: access.keys.accountID, dataKey: access.keys.dataKey,
                            collection: .libraries, recordID: libraryID)
    }

    private func decodeLibraryRecord(_ record: SealedSyncRecord, libraryID: Data,
                                     access: SyncAccountAccess) throws(SyncError) -> LibraryMembership {
        let json = try sync.openRecord(record, accountID: access.keys.accountID, dataKeys: access.keys.dataKeys,
                                       collection: .libraries, recordID: libraryID)
        let membership: LibraryMembership
        do { membership = try JSONDecoder().decode(LibraryMembership.self, from: json) }
        catch { throw .invalidRecord }
        if membership.owner == access.keys.accountHeader {
            let ownerKey = try sync.crypto.x25519PublicKey(privateKey: access.keys.inboxKey)
            guard membership.o == Wire.base64URL(ownerKey), membership.join == nil else { throw .invalidRecord }
        }
        return try membership.validated(libraryID: libraryID, sync: sync)
    }

    func libraryCheckpoint(epoch: UInt64, r: String?, libraryID: Data,
                           record: LibraryMembership) throws(SyncAccountError) -> LibraryCheckpoint {
        guard epoch > 0 else { throw .libraryUnverified }
        if epoch > 1 {
            guard let r, Wire.readBase64URL(r, count: Wire.keySize) != nil else { throw .libraryUnverified }
            return LibraryCheckpoint(epoch: epoch, r: r)
        }
        guard r == nil, let ownerID = Wire.readHexID(record.owner),
              let ownerKey = Wire.readBase64URL(record.o, count: Wire.keySize) else { throw .libraryUnverified }
        do {
            let genesis = try sync.libraryGenesis(libraryID: libraryID, ownerID: ownerID, ownerInboxPublicKey: ownerKey)
            return LibraryCheckpoint(epoch: 1, r: Wire.base64URL(genesis))
        } catch { throw .crypto(error) }
    }

    func checkLibraryPage(_ page: SyncLibraryChangesPage, expected: LibraryCheckpoint) throws(SyncAccountError) {
        guard page.epoch >= expected.epoch else { throw .libraryRollback }
        guard page.epoch == expected.epoch, expected.epoch == 1 ? page.r == nil : page.r == expected.r else {
            throw .libraryConflict
        }
    }

    func verifiedLibraryHistory(libraryID: Data, record: LibraryMembership, access: SyncAccountAccess,
                                summary: SyncLibrarySummary? = nil) async throws(SyncAccountError) -> VerifiedLibraryHistory {
        guard let ownerKey = Wire.readBase64URL(record.o, count: Wire.keySize) else { throw .libraryUnverified }
        var entries = try await performServerCall(access) {
            try await access.client.libraryHistory(access.keys, libraryID: libraryID)
        }
        if let summary, let r = summary.r,
           let parent = summary.parentR ?? entries.first(where: { $0.epoch == summary.epoch && $0.r == r })?.parentR {
            if let box = summary.keyBox {
                entries.append(SyncLibraryHistoryEntry(kind: .box, epoch: summary.epoch, r: r, parentR: parent,
                                                       enc: box.enc, ciphertext: box.ciphertext))
            }
            if let activation = summary.activation {
                entries.append(SyncLibraryHistoryEntry(kind: .activation, epoch: summary.epoch, r: r, parentR: parent,
                                                       enc: activation.enc, ciphertext: activation.ciphertext))
            }
        }
        var history = VerifiedLibraryHistory()
        var parents: [LibraryCheckpoint: Set<String>] = [:]
        for entry in entries where entry.kind == .box {
            if let parent = entry.parentR {
                parents[LibraryCheckpoint(epoch: entry.epoch, r: entry.r), default: []].insert(parent)
            }
        }
        var conflictingBoxes: Set<VerifiedLibraryHistory.Rotation> = []
        for entry in entries {
            let checkpoint = LibraryCheckpoint(epoch: entry.epoch, r: entry.r)
            let possibleParents = parents[checkpoint] ?? []
            let parentText = entry.parentR ?? (possibleParents.count == 1 ? possibleParents.first : nil)
            guard let parentText, let r = Wire.readBase64URL(entry.r, count: Wire.keySize),
                  let parent = Wire.readBase64URL(parentText, count: Wire.keySize),
                  entry.epoch > 1, r != parent else { continue }
            let rotation = VerifiedLibraryHistory.Rotation(checkpoint: checkpoint, parentR: parentText)
            let context = SyncLibraryBoxContext(server: access.client.address.text, libraryID: libraryID,
                                                epoch: entry.epoch, r: r, parentR: parent,
                                                memberAccountID: access.keys.accountID)
            switch entry.kind {
            case .box:
                guard let key = try? sync.openLibraryKeyBox(entry.box, context: context, ownerInboxPublicKey: ownerKey,
                                                            inboxPrivateKey: access.keys.inboxKey) else { continue }
                if let existing = history.boxes[rotation], existing != key {
                    conflictingBoxes.insert(rotation)
                }
                history.boxes[rotation] = key
            case .activation:
                if (try? sync.openLibraryActivation(entry.box, context: context, ownerInboxPublicKey: ownerKey,
                                                    inboxPrivateKey: access.keys.inboxKey)) != nil {
                    history.activations.insert(rotation)
                }
            }
        }
        guard conflictingBoxes.isDisjoint(with: history.activations) else { throw .libraryHistoryConflict }
        return history
    }
}
