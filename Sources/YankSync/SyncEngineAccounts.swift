// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncEngine {
    func publishDevice(_ record: SyncDeviceRecord, adapter: SyncDevices) async throws {
        guard await state.acquireEngine() else { throw SyncEngineError.alreadyRunning }
        do {
            let id = try SyncRecordID(collection: .devices, id: record.id)
            try await pushItem(record.localItem(), id: id, adapter: adapter, info: limits())
            let snapshot = await state.snapshot()
            guard snapshot.records[id]?.agreement != nil,
                  let registered = snapshot.devices?[record.id],
                  registered.requestHash.value == record.requestHash.value,
                  registered == snapshot.acknowledgedDevice else {
                throw SyncEngineError.conflictsExhausted
            }
            await state.releaseEngine()
        } catch {
            await state.releaseEngine()
            throw error
        }
    }

    func pollDevices() async throws {
        let info = try await limits()
        var cursor = RecordCollection.clips.rawValue + "/" + String(repeating: "f", count: 2 * Wire.idSize)
        while true {
            try checkCancellation()
            let page = try await client.listRecords(keys, after: cursor)
            var previous = cursor
            var opened: [OpenedItem] = []
            var reachedOtherCollection = false
            for entry in page.records {
                let current = "\(entry.collection)/\(entry.id)"
                guard current > previous else { throw SyncHTTPError.invalidResponse }
                previous = current
                if entry.collection > RecordCollection.devices.rawValue {
                    reachedOtherCollection = true
                    break
                }
                guard entry.collection == RecordCollection.devices.rawValue,
                      let adapter = adapters[.devices] else { continue }
                let id = try entry.recordID()
                if await state.agreement(for: id)?.position ?? 0 >= entry.position { continue }
                let record = try await client.getRecord(keys, id)
                guard record.entry.position >= entry.position else { throw SyncHTTPError.invalidResponse }
                opened.append(try await readItem(record, id: id, adapter: adapter, info: info))
            }
            if let adapter = adapters[.devices], !opened.isEmpty { _ = try await merge(opened, using: adapter) }
            if reachedOtherCollection { return }
            guard page.next == previous, !page.more || previous != cursor else {
                throw SyncHTTPError.invalidResponse
            }
            if !page.more { return }
            cursor = page.next
        }
    }

    func rebase(from oldState: SyncState) async throws {
        let info = try await limits()
        var items: [RecordCollection: [SyncIncomingItem]] = [:]
        var receipts: [SyncRecordID: SyncState.RecordState] = [:]
        var after: UInt64 = 0
        while true {
            try checkCancellation()
            let page = try await client.changes(keys, after: after)
            let start = after
            for record in page.records {
                guard record.entry.position > after else { throw SyncHTTPError.invalidResponse }
                after = record.entry.position
                let id = try record.entry.recordID()
                if id.collection == .account { continue }
                guard let adapter = adapters[id.collection] else { continue }
                let opened = try await readItem(record, id: id, adapter: adapter, info: info)
                if let error = opened.fileErrors.first { throw error }
                items[id.collection, default: []].append(opened.item)
                receipts[id] = SyncState.RecordState(agreement: opened.agreement)
            }
            guard page.next == after, !page.more || after > start else { throw SyncHTTPError.invalidResponse }
            if !page.more { break }
        }
        let collections = adapters.keys.sorted { lhs, rhs in
            if lhs == .settings { return rhs != .settings }
            if rhs == .settings { return false }
            return lhs.rawValue < rhs.rawValue
        }
        for collection in collections {
            guard let adapter = adapters[collection] else { continue }
            try checkCancellation()
            let baselines = await oldState.rebaseBaselines(for: collection)
            try await adapter.rebase(on: items[collection] ?? [], baselines: baselines)
        }
        let bookmark = after
        let records = receipts
        try await save {
            $0.bookmark = bookmark
            $0.records = records
        }
    }
}
