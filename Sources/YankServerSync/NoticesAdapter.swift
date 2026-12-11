// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

/// Syncs the `notices` collection. A notice never changes, so there are no field clocks: a record is the
/// notice, or a deletion that is kept for good. The shape is `docs/SYNC-ITEMS.md`, "Notices".
@MainActor
public final class NoticesCollectionAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .notices
    private nonisolated static let created = "createdAt"
    private nonisolated static let deleted = "deletedAt"
    private let store: any NoticeSyncStore
    private let metadata: SyncMetadata

    public init(store: any NoticeSyncStore, metadataDirectory: URL) throws(SyncError) {
        self.store = store
        metadata = try SyncMetadata(directory: metadataDirectory, collection: .notices)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        try store.noticesForSync.map { entry throws(SyncError) in try uploadItem(entry) }
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        return try store.noticesForSync.first { $0.id == uuid }.map { entry throws(SyncError) in try uploadItem(entry) }
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        switch try Self.parse(item) {
        case .live(let notice): notice.createdAt
        case .deleted(_, let at): at
        }
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        let remote = try items.map { item throws(SyncError) in try Self.parse(item) }
        let local = byID(store.noticesForSync)
        var combined = local
        var entries = metadata.entries
        for entry in remote {
            combined[entry.id] = combined[entry.id].map { NoticeEntry.reconcile($0, entry) } ?? entry
            let localFields = try local[entry.id].map { value throws(SyncError) in try versions(value) } ?? [:]
            entries[entry.id.syncBytes, default: .init()].receive(try versions(entry), local: localFields)
        }
        try metadata.save(entries)
        try replace(combined, opened: items, remote: remote)
        let affected = Set(items.map(\.id))
        let result = try combined.values.filter { affected.contains($0.id.syncBytes) }
            .map { entry throws(SyncError) in try uploadItem(entry) }
        return SyncMergeResult(items: result)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[item.id, default: .init()].settle(try versions(Self.parse(item)))
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        let remote = try items.map { item throws(SyncError) in try Self.parse(item) }
        var next = byID(remote)
        for local in store.noticesForSync {
            let id = local.id.syncBytes
            let changes = try (metadata.entries[id] ?? .init()).localChanges(versions(local), baseline: baselines[id])
            if let successor = next[local.id] {
                next[local.id] = NoticeEntry.reconcile(local, successor)
            } else if !changes.isEmpty {
                next[local.id] = local
            }
        }
        var entries: [Data: SyncMetadata.Entry] = [:]
        for entry in remote { entries[entry.id.syncBytes, default: .init()].settle(try versions(entry)) }
        try replace(next, opened: items, remote: remote)
        try metadata.save(entries)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) throws(SyncError) -> Bool {
        throw .invalidFileDescriptor
    }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent)
        throws(SyncError) {
        throw .invalidFileDescriptor
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        throw .invalidFileDescriptor
    }

    nonisolated static func parse(_ item: SyncIncomingItem) throws(SyncError) -> NoticeEntry {
        guard item.files.isEmpty else { throw .invalidFileDescriptor }
        let id = try UUID(syncBytes: item.id)
        let object = try decodeItem(ItemObject.self, item.json)
        if let deletedAt = object[Self.deleted] {
            guard object["notice"] == nil else { throw .invalidRecord }
            return .deleted(id: id, at: try decodeItem(ItemTime.self, encodeItem(deletedAt)).date)
        }
        guard case .object(var fields)? = object["notice"],
              case .string(let type)? = fields.removeValue(forKey: "type"), !type.isEmpty,
              case .string(let from)? = fields.removeValue(forKey: "from"),
              let created = fields.removeValue(forKey: Self.created),
              let expires = fields.removeValue(forKey: "expires") else { throw .invalidRecord }
        let to = try optionalString("to", in: &fields)
        let title = try optionalString("title", in: &fields)
        let body = try optionalString("body", in: &fields)
        let text = try optionalString("text", in: &fields)
        let detail = fields.removeValue(forKey: "detail")
        return .live(Notice(id: id, typeName: type, from: from, to: to,
                            createdAt: try decodeItem(ItemTime.self, encodeItem(created)).date,
                            expires: try decodeItem(ItemTime.self, encodeItem(expires)).date,
                            title: title, body: body, text: text, detail: detail, unknown: fields))
    }

    private nonisolated static func optionalString(_ key: String, in fields: inout ItemObject) throws(SyncError) -> String? {
        switch fields.removeValue(forKey: key) {
        case nil, .null?: nil
        case .string(let value)?: value
        default: throw .invalidRecord
        }
    }

    private func uploadItem(_ entry: NoticeEntry) throws(SyncError) -> SyncLocalItem {
        try Self.localItem(entry, sealed: (store as? any SealedNoticeStore)?.sealedNotice(id: entry.id))
    }

    nonisolated static func localItem(_ entry: NoticeEntry, sealed: SealedSyncRecord? = nil) throws(SyncError) -> SyncLocalItem {
        let id = entry.id.syncBytes
        switch entry {
        case .deleted(_, let at):
            let json = try encodeItem([Self.deleted: ItemJSON.integer(ItemTime(at).milliseconds)])
            return try SyncLocalItem(id: id, json: json, newestChange: at)
        case .live(let notice):
            var fields = notice.unknown
            fields["type"] = .string(notice.typeName)
            fields["from"] = .string(notice.from)
            fields[Self.created] = .integer(try ItemTime(notice.createdAt).milliseconds)
            fields["expires"] = .integer(try ItemTime(notice.expires).milliseconds)
            fields["to"] = notice.to.map(ItemJSON.string)
            fields["title"] = notice.title.map(ItemJSON.string)
            fields["body"] = notice.body.map(ItemJSON.string)
            fields["text"] = notice.text.map(ItemJSON.string)
            fields["detail"] = notice.detail
            let json = try encodeItem(["notice": ItemJSON.object(fields)])
            return try SyncLocalItem(id: id, json: json, newestChange: notice.createdAt, sealedNotice: sealed)
        }
    }

    private func versions(_ entry: NoticeEntry) throws(SyncError) -> [String: FieldVersion] {
        switch entry {
        case .deleted(_, let at):
            let time = try ItemTime(at)
            return [Self.deleted: try FieldVersion(time, at: time)]
        case .live(let notice):
            let time = try ItemTime(notice.createdAt)
            return [Self.created: try FieldVersion(time, at: time)]
        }
    }

    private func replace(_ entries: [UUID: NoticeEntry], opened: [SyncIncomingItem], remote: [NoticeEntry]) throws(SyncError) {
        #if os(macOS)
        if let store = store as? any OpenedNoticeStore {
            var openingKeys: [UUID: Data] = [:]
            for (item, entry) in zip(opened, remote) {
                guard case .live(let notice) = entry, notice.kind == .typedText, entry == entries[entry.id],
                      let keyID = item.noticeOpeningKeyID else { continue }
                openingKeys[entry.id] = keyID
            }
            do { try store.replaceOpenedNotices(Array(entries.values), openingKeys: openingKeys) }
            catch { throw .inputOutput }
            return
        }
        #endif
        guard entries != byID(store.noticesForSync) else { return }
        do { try store.replaceNoticesForSync(Array(entries.values)) }
        catch { throw .inputOutput }
    }

    private func byID(_ entries: [NoticeEntry]) -> [UUID: NoticeEntry] {
        Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }
}

#if os(macOS)
@MainActor
protocol OpenedNoticeStore: NoticeSyncStore {
    func replaceOpenedNotices(_ entries: [NoticeEntry], openingKeys: [UUID: Data]) throws
}
#endif


@MainActor
protocol SealedNoticeStore {
    func sealedNotice(id: UUID) -> SealedSyncRecord?
}
