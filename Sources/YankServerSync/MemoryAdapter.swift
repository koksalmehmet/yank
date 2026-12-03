// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

@MainActor
public final class MemoryCollectionAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .memory
    private let store: any HistoryMemorySyncStore
    private let metadata: SyncMetadata

    public init(store: any HistoryMemorySyncStore, metadataDirectory: URL) throws(SyncError) {
        self.store = store
        metadata = try SyncMetadata(directory: metadataDirectory, collection: .memory)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        try store.memoryLibraryForSync.allRecords.map { record throws(SyncError) in try localItem(record) }
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        guard let record = store.memoryLibraryForSync.record(id: uuid) else { return nil }
        return try localItem(record)
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try MemoryWire(decode(item)).newestChange.date
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        let remote = try read(items)
        let current = store.memoryLibraryForSync
        let local = byID(current.allRecords)
        let combined = HistoryMemoryLibrary.reconcile(
            current, HistoryMemoryLibrary(allRecords: remote.map(\.record))
        )
        try replace(combined)
        let saved = store.memoryLibraryForSync
        let winners = byID(saved.allRecords)
        var entries = metadata.entries
        for item in remote {
            let wire = try MemoryWire(item.record)
            let localFields = try local[item.id].map { record throws(SyncError) in
                try MemoryWire(record).versions()
            } ?? [:]
            entries[item.id, default: .init()].receive(try wire.versions(), local: localFields)
            if let winner = winners[item.id],
               try MemoryWire(winner).forgotten.changedAt == wire.forgotten.changedAt {
                entries[item.id, default: .init()].extras = item.extras
            }
        }
        try metadata.save(entries)
        let affected = Set(items.map(\.id))
        let result = try saved.allRecords.filter { affected.contains($0.id.syncBytes) }.map {
            record throws(SyncError) in try localItem(record)
        }
        return SyncMergeResult(items: result)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[item.id, default: .init()].settle(try MemoryWire(decode(item)).versions())
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        let remote = try read(items)
        var next = byID(remote.map(\.record))
        let current = store.memoryLibraryForSync
        for local in current.allRecords {
            let id = local.id.syncBytes
            let wire = try MemoryWire(local)
            let changes = try (metadata.entries[id] ?? .init()).localChanges(wire.versions(), baseline: baselines[id])
            if let successor = next[id] {
                let keep = try wire.rebasing(onto: MemoryWire(successor), changes: changes)
                next[id] = try record(keep, id: local.id)
            } else if changes.contains("createdAt") {
                next[id] = local
            }
        }
        var entries: [Data: SyncMetadata.Entry] = [:]
        for item in remote {
            entries[item.id, default: .init()].settle(try MemoryWire(item.record).versions())
            entries[item.id, default: .init()].extras = item.extras
        }
        try replace(HistoryMemoryLibrary(allRecords: Array(next.values)))
        try metadata.save(entries)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) -> Bool { false }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) throws(SyncError) {
        throw .invalidFileDescriptor
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidFileDescriptor
    }

    private func localItem(_ record: HistoryMemoryRecord) throws(SyncError) -> SyncLocalItem {
        let wire = try MemoryWire(record)
        let id = record.id.syncBytes
        let known = try decodeItem(ItemObject.self, encodeItem(wire))
        let entry = metadata.entries[id]
        let forgottenVersion = try wire.forgotten.version()
        let extras = record.kind == .item && wire.forgotten.value && entry?.settled["forgotten"] != forgottenVersion
            ? [:] : entry?.extras ?? [:]
        let json = try encodeItem(known.addingUnknown(extras))
        return try SyncLocalItem(id: id, json: json, newestChange: wire.newestChange.date)
    }

    private func replace(_ library: HistoryMemoryLibrary) throws(SyncError) {
        guard library != store.memoryLibraryForSync else { return }
        do { try store.replaceMemoryForSync(library) }
        catch { throw .inputOutput }
    }

    private func decode(_ item: SyncIncomingItem) throws(SyncError) -> HistoryMemoryRecord {
        guard item.files.isEmpty else { throw .invalidFileDescriptor }
        let fields = try decodeItem(ItemObject.self, item.json).filter { MemoryWire.keys.contains($0.key) }
        return try record(decodeItem(MemoryWire.self, encodeItem(fields)), id: UUID(syncBytes: item.id))
    }

    private func read(_ items: [SyncIncomingItem]) throws(SyncError)
        -> [(id: Data, record: HistoryMemoryRecord, extras: ItemObject)] {
        try items.map { item throws(SyncError) in
            let object = try decodeItem(ItemObject.self, item.json)
            let extras = object.unknown(excluding: MemoryWire.keys, nested: MemoryWire.nestedKeys)
            return (item.id, try decode(item), extras)
        }
    }

    private func record(_ wire: MemoryWire, id: UUID) throws(SyncError) -> HistoryMemoryRecord {
        guard let kind = HistoryMemoryRecord.Kind(rawValue: wire.kind) else { throw .invalidRecord }
        let origin: HistoryMemoryRecord.Origin?
        if let rawOrigin = wire.origin {
            guard let parsed = HistoryMemoryRecord.Origin(rawValue: rawOrigin) else { throw .invalidRecord }
            origin = parsed
        } else {
            origin = nil
        }
        switch kind {
        case .item:
            if wire.forgotten.value {
                guard origin == nil, wire.text == nil, wire.sourceApp == nil, wire.sourceBundleID == nil else {
                    throw .invalidRecord
                }
            } else {
                guard origin != nil, let text = wire.text, !text.isEmpty else { throw .invalidRecord }
            }
        case .forgetClip:
            break
        case .forgetApp:
            guard let app = wire.sourceApp, !app.isEmpty else { throw .invalidRecord }
        case .forgetRange:
            guard wire.rangeStart != nil, wire.rangeEnd != nil else { throw .invalidRecord }
        }
        return HistoryMemoryRecord(
            id: id,
            kind: kind,
            createdAt: wire.createdAt.date,
            origin: origin,
            text: wire.text,
            sourceApp: wire.sourceApp,
            sourceBundleID: wire.sourceBundleID,
            rangeStart: wire.rangeStart?.date,
            rangeEnd: wire.rangeEnd?.date,
            forgotten: wire.forgotten.local
        )
    }

    private func byID(_ records: [HistoryMemoryRecord]) -> [Data: HistoryMemoryRecord] {
        Dictionary(records.map { ($0.id.syncBytes, $0) }, uniquingKeysWith: { _, last in last })
    }
}

private struct MemoryWire: Codable {
    var kind: String
    var createdAt: ItemTime
    var origin: String?
    var text: String?
    var sourceApp: String?
    var sourceBundleID: String?
    var rangeStart: ItemTime?
    var rangeEnd: ItemTime?
    var forgotten: WireField<Bool>

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case kind, createdAt, origin, text, sourceApp, sourceBundleID, rangeStart, rangeEnd, forgotten
    }

    static let keys = Set(CodingKeys.allCases.map(\.rawValue))
    static let nestedKeys: [String: Set<String>] = ["forgotten": ["value", "changedAt"]]

    init(_ record: HistoryMemoryRecord) throws(SyncError) {
        kind = record.kind.rawValue
        createdAt = try ItemTime(record.createdAt)
        origin = record.origin?.rawValue
        text = record.text
        sourceApp = record.sourceApp
        sourceBundleID = record.sourceBundleID
        rangeStart = try record.rangeStart.map { date throws(SyncError) in try ItemTime(date) }
        rangeEnd = try record.rangeEnd.map { date throws(SyncError) in try ItemTime(date) }
        forgotten = try WireField(record.forgotten)
    }

    var newestChange: ItemTime { max(createdAt, forgotten.changedAt) }

    func versions() throws(SyncError) -> [String: FieldVersion] {
        try [
            "createdAt": FieldVersion(createdAt, at: createdAt),
            "forgotten": forgotten.version(),
        ]
    }

    func rebasing(onto remote: Self, changes: Set<String>) -> Self {
        if forgotten.changedAt != remote.forgotten.changedAt || forgotten.value != remote.forgotten.value {
            let wins = forgotten.changedAt > remote.forgotten.changedAt
                || (forgotten.changedAt == remote.forgotten.changedAt && forgotten.value)
            return changes.contains("forgotten") && wins ? self : remote
        }
        return remote
    }
}
