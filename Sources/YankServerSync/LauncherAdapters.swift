// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

struct WireField<Value: Codable & Equatable & Sendable>: Codable {
    let value: Value
    let changedAt: ItemTime

    private enum CodingKeys: String, CodingKey { case value, changedAt }

    init(_ field: LauncherField<Value>) throws(SyncError) {
        value = field.value
        changedAt = try ItemTime(field.changedAt)
    }

    var local: LauncherField<Value> { .init(value: value, changedAt: changedAt.date) }

    func version() throws(SyncError) -> FieldVersion {
        try FieldVersion(value, at: changedAt)
    }
}

@MainActor
public final class LauncherCollectionAdapter: SyncCollectionAdapter {
    public enum Kind: Sendable { case snippets, quicklinks }

    public nonisolated let collection: RecordCollection
    private let store: any LauncherLibrarySyncStore
    private let metadata: SyncMetadata

    public init(_ kind: Kind, store: any LauncherLibrarySyncStore, metadataDirectory: URL) throws(SyncError) {
        collection = kind == .snippets ? .snippets : .quicklinks
        self.store = store
        metadata = try SyncMetadata(directory: metadataDirectory, collection: collection)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        try records(store.libraryForSync).map { record throws(SyncError) in try localItem(record) }
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        let library = store.libraryForSync
        if collection == .snippets {
            guard let item = library.allSnippets.first(where: { $0.id == uuid }) else { return nil }
            return try localItem(.snippet(item))
        }
        guard let item = library.allQuicklinks.first(where: { $0.id == uuid }) else { return nil }
        return try localItem(.quicklink(item))
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try decode(item).wire().newestChange.date
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        let remote = try read(items)
        let current = store.libraryForSync
        let local = byID(records(current))
        let combined = LauncherLibrary.reconcile(current, library(remote.map(\.record), keeping: current))
        let winners = byID(records(combined))
        var entries = metadata.entries
        for item in remote {
            let wire = try item.record.wire()
            let localFields = try local[item.id].map { record throws(SyncError) in try record.wire().versions() } ?? [:]
            entries[item.id, default: .init()].receive(try wire.versions(), local: localFields)
            if let winner = winners[item.id], try winner.wire().deleted.changedAt == wire.deleted.changedAt {
                entries[item.id, default: .init()].extras = item.extras
            }
        }
        try metadata.save(entries)
        try replace(combined)
        let affected = Set(items.map(\.id))
        let result = try records(combined).filter { affected.contains($0.id.syncBytes) }.map {
            record throws(SyncError) in try localItem(record)
        }
        return SyncMergeResult(items: result)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[item.id, default: .init()].settle(try decode(item).wire().versions())
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        let remote = try read(items)
        var next = byID(remote.map(\.record))
        let current = store.libraryForSync
        for local in records(current) {
            let id = local.id.syncBytes
            let wire = try local.wire()
            let changes = try (metadata.entries[id] ?? .init()).localChanges(wire.versions(), baseline: baselines[id])
            if let successor = next[id] {
                let keep = try wire.rebasing(onto: successor.wire(), changes: changes)
                next[id] = try record(keep, id: local.id)
            } else if changes.contains("createdAt") {
                next[id] = local
            }
        }
        var entries: [Data: SyncMetadata.Entry] = [:]
        for item in remote {
            entries[item.id, default: .init()].settle(try item.record.wire().versions())
            entries[item.id, default: .init()].extras = item.extras
        }
        try replace(library(Array(next.values), keeping: current))
        try metadata.save(entries)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) -> Bool { false }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) throws(SyncError) {
        throw .invalidFileDescriptor
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidFileDescriptor
    }

    private func localItem(_ record: LauncherRecord) throws(SyncError) -> SyncLocalItem {
        let wire = try record.wire()
        let id = record.id.syncBytes
        let known = try decodeItem(ItemObject.self, encodeItem(wire))
        let entry = metadata.entries[id]
        let deletion = try wire.deleted.version()
        let extras = wire.deleted.value && entry?.settled["deleted"] != deletion ? [:] : entry?.extras ?? [:]
        let json = try encodeItem(known.addingUnknown(extras))
        return try SyncLocalItem(id: id, json: json, newestChange: wire.newestChange.date)
    }

    private func replace(_ library: LauncherLibrary) throws(SyncError) {
        guard library != store.libraryForSync else { return }
        do { try store.replaceLibraryForSync(library) }
        catch { throw .inputOutput }
    }

    private func decode(_ item: SyncIncomingItem) throws(SyncError) -> LauncherRecord {
        guard item.files.isEmpty else { throw .invalidFileDescriptor }
        let fields = try decodeItem(ItemObject.self, item.json).filter { knownFields.contains($0.key) }
        return try record(decodeItem(LauncherWire.self, encodeItem(fields)), id: UUID(syncBytes: item.id))
    }

    private var knownFields: Set<String> {
        collection == .snippets ? LauncherWire.keys.subtracting(["address"])
            : LauncherWire.keys.subtracting(["text"])
    }

    private func read(_ items: [SyncIncomingItem]) throws(SyncError)
        -> [(id: Data, record: LauncherRecord, extras: ItemObject)] {
        try items.map { item throws(SyncError) in
            let object = try decodeItem(ItemObject.self, item.json)
            let extras = object.unknown(excluding: knownFields,
                                        nested: LauncherWire.nestedKeys.filter { knownFields.contains($0.key) })
            return (item.id, try decode(item), extras)
        }
    }

    private func record(_ wire: LauncherWire, id: UUID) throws(SyncError) -> LauncherRecord {
        if collection == .snippets {
            guard let keyword = wire.keyword, let text = wire.text else { throw .invalidRecord }
            if wire.deleted.value, !wire.name.value.isEmpty || keyword.value != nil || !text.value.isEmpty
                || wire.group?.value != nil {
                throw .invalidRecord
            }
            return .snippet(.init(id: id, createdAt: wire.createdAt.date, nameField: wire.name.local,
                                  keywordField: keyword.local, textField: text.local,
                                  groupField: wire.group?.local, deletion: wire.deleted.local))
        }
        guard let address = wire.address else { throw .invalidRecord }
        if wire.deleted.value, !wire.name.value.isEmpty || !address.value.isEmpty || wire.keyword?.value != nil
            || wire.group?.value != nil {
            throw .invalidRecord
        }
        return .quicklink(.init(id: id, createdAt: wire.createdAt.date, nameField: wire.name.local,
                                addressField: address.local, keywordField: wire.keyword?.local,
                                groupField: wire.group?.local, deletion: wire.deleted.local))
    }

    private func records(_ library: LauncherLibrary) -> [LauncherRecord] {
        collection == .snippets ? library.allSnippets.map(LauncherRecord.snippet)
            : library.allQuicklinks.map(LauncherRecord.quicklink)
    }

    private func byID(_ records: [LauncherRecord]) -> [Data: LauncherRecord] {
        Dictionary(records.map { ($0.id.syncBytes, $0) }, uniquingKeysWith: { _, last in last })
    }

    private func library(_ records: [LauncherRecord], keeping other: LauncherLibrary) -> LauncherLibrary {
        let snippets = records.compactMap { if case .snippet(let value) = $0 { value } else { nil } }
        let quicklinks = records.compactMap { if case .quicklink(let value) = $0 { value } else { nil } }
        return LauncherLibrary(allSnippets: collection == .snippets ? snippets : other.allSnippets,
                               allQuicklinks: collection == .quicklinks ? quicklinks : other.allQuicklinks)
    }
}

private enum LauncherRecord {
    case snippet(LauncherSnippet)
    case quicklink(LauncherQuicklink)

    var id: UUID {
        switch self {
        case .snippet(let value): value.id
        case .quicklink(let value): value.id
        }
    }

    func wire() throws(SyncError) -> LauncherWire {
        switch self {
        case .snippet(let value):
            try LauncherWire(createdAt: ItemTime(value.createdAt), name: WireField(value.nameField),
                             keyword: WireField(value.keywordField), text: WireField(value.textField),
                             group: WireField(value.groupField), deleted: WireField(value.deletion))
        case .quicklink(let value):
            try LauncherWire(createdAt: ItemTime(value.createdAt), name: WireField(value.nameField),
                             keyword: WireField(value.keywordField), address: WireField(value.addressField),
                             group: WireField(value.groupField), deleted: WireField(value.deletion))
        }
    }
}

private struct LauncherWire: Codable {
    var createdAt: ItemTime
    var name: WireField<String>
    var keyword: WireField<String?>? = nil
    var text: WireField<String>? = nil
    var address: WireField<String>? = nil
    var group: WireField<String?>? = nil
    var deleted: WireField<Bool>

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case createdAt, name, keyword, text, address, group, deleted
    }

    static let keys = Set(CodingKeys.allCases.map(\.rawValue))
    static let nestedKeys = Dictionary(uniqueKeysWithValues:
        (keys.subtracting(["createdAt"])).map { ($0, Set(["value", "changedAt"])) })

    var newestChange: ItemTime {
        [name.changedAt, keyword?.changedAt, text?.changedAt, address?.changedAt, group?.changedAt, deleted.changedAt]
            .compactMap { $0 }.reduce(createdAt, max)
    }

    func versions() throws(SyncError) -> [String: FieldVersion] {
        try ["createdAt": FieldVersion(createdAt, at: createdAt), "name": name.version(),
             "keyword": keyword?.version(), "text": text?.version(),
             "address": address?.version(), "group": group?.version(),
             "deleted": deleted.version()].compactMapValues { $0 }
    }

    func rebasing(onto remote: Self, changes: Set<String>) -> Self {
        if deleted.changedAt != remote.deleted.changedAt || deleted.value != remote.deleted.value {
            let wins = deleted.changedAt > remote.deleted.changedAt
                || (deleted.changedAt == remote.deleted.changedAt && deleted.value)
            return changes.contains("deleted") && wins ? self : remote
        }
        guard !deleted.value else { return remote }
        var copy = remote
        if changes.contains("name"), name.changedAt >= remote.name.changedAt { copy.name = name }
        if changes.contains("keyword"), let keyword, let other = remote.keyword,
           keyword.changedAt >= other.changedAt { copy.keyword = keyword }
        if changes.contains("text"), let text, let other = remote.text,
           text.changedAt >= other.changedAt { copy.text = text }
        if changes.contains("address"), let address, let other = remote.address,
           address.changedAt >= other.changedAt { copy.address = address }
        if changes.contains("group"), let group, let other = remote.group,
           group.changedAt >= other.changedAt { copy.group = group }
        return copy
    }
}
