// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncAccountCoordinator {
    /// A chain of 16 keys drops the key after the original one at the next rotation, and with it that key's data
    /// key. This makes every record that opens only under that data key open under the newest one, which every
    /// approved device holds, before the rotation is sent. It does nothing for a shorter chain.
    ///
    /// The pass keeps no state on disk: after a crash it starts again, and a record it already wrote back opens
    /// under the newest key and is left alone. `settled` holds the position of each record seen to be safe, so a
    /// second pass, made just before the rotation is sent, fetches only records that were added or changed since.
    /// Returns the updated `settled`.
    ///
    /// A record that another device writes under the dropped key after the last pass, or that opens under no key,
    /// is unreadable once the key is gone. A device that holds its plaintext writes it again at its next sync.
    func resealRecordsOfDroppedKey(_ access: SyncAccountAccess, settled: [SyncRecordID: UInt64]) async throws
        -> [SyncRecordID: UInt64] {
        guard access.seed.count == Wire.seedSize * Wire.maxChainLength else { return settled }
        // The data keys run newest first, so the key after the original one is the second from the end.
        let droppedIndex = access.keys.dataKeys.count - 2
        var settled = settled
        var cursor: String?
        repeat {
            let page = try await access.client.listRecords(access.keys, after: cursor)
            for entry in page.records {
                // A collection this version does not know is not one it can open.
                guard let id = try? entry.recordID(), settled[id] != entry.position else { continue }
                settled[id] = try await resealIfSealedUnderDroppedKey(id, access: access, droppedIndex: droppedIndex)
            }
            cursor = page.more ? page.next : nil
        } while cursor != nil
        return settled
    }

    /// Writes the record back under the newest data key if only the dropped key opens it. Returns the position the
    /// record has afterwards, or nil if it is gone, was changed by another device meanwhile or opens under no key.
    private func resealIfSealedUnderDroppedKey(_ id: SyncRecordID, access: SyncAccountAccess,
                                               droppedIndex: Int) async throws -> UInt64? {
        let remote: SyncRemoteRecord
        do { remote = try await access.client.getRecord(access.keys, id) }
        catch SyncHTTPError.notFound { return nil }
        let sealed = try remote.sealedRecord()
        guard let opened = openingKey(of: sealed, id: id, keys: access.keys) else { return nil }
        guard opened.index == droppedIndex else { return remote.entry.position }
        let resealed = try sync.sealRecord(opened.json, accountID: access.keys.accountID, dataKey: access.keys.dataKey,
                                           collection: id.collection, recordID: id.id)
        do {
            return try await access.client.putRecord(access.keys, id, record: resealed,
                                                     basedOn: remote.entry.position)
        } catch SyncHTTPError.conflict(_) { return nil }
    }

    /// The plaintext of a record and the place of the data key that opened it, counted from the newest. Nil when no
    /// key opens it or it is malformed: nothing can read such a record, so there is nothing to keep.
    private func openingKey(of sealed: SealedSyncRecord, id: SyncRecordID,
                            keys: AccountKeys) -> (index: Int, json: Data)? {
        for (index, dataKey) in keys.dataKeys.enumerated() {
            do {
                let json = try sync.openRecord(sealed, accountID: keys.accountID, dataKey: dataKey,
                                               collection: id.collection, recordID: id.id)
                return (index, json)
            } catch SyncError.authenticationFailed { continue } catch { return nil }
        }
        return nil
    }
}
