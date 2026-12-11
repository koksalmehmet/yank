// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

/// Syncs the `saved` collection: notes, pages, meetings and files. The record shape is
/// `docs/SYNC-ITEMS.md`, "Saved items".
@MainActor
public final class SavedCollectionAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .saved
    private let store: any SavedSyncStore
    private let metadata: SyncMetadata

    public init(store: any SavedSyncStore, metadataDirectory: URL) throws(SyncError) {
        self.store = store
        metadata = try SyncMetadata(directory: metadataDirectory, collection: .saved)
    }

    /// The Saved items that are not deleted, as this device holds them now. The inbox importer checks them so an
    /// item that is already saved is not saved twice.
    public func liveRecords() -> [SavedRecord] {
        store.savedForSync.filter { !$0.isDeleted }
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        var items: [SyncLocalItem] = []
        for record in store.savedForSync {
            if let item = try offered(record) { items.append(item) }
        }
        return items
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        guard let record = store.savedForSync.first(where: { $0.id == uuid }) else { return nil }
        return try offered(record)
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        try parse(item).record.newestChange
    }

    public func merge(_ items: [SyncIncomingItem]) throws(SyncError) -> SyncMergeResult {
        let remote = try items.map { item throws(SyncError) in try parse(item) }
        let local = byID(store.savedForSync)
        var combined = local
        var entries = metadata.entries
        for incoming in remote {
            let record = incoming.record
            let winner = combined[record.id].map { SavedRecord.reconcile($0, record) } ?? record
            combined[record.id] = winner
            let localFields = try local[record.id].map { value throws(SyncError) in try versions(value) } ?? [:]
            entries[record.id.syncBytes, default: .init()].receive(try versions(record), local: localFields)
            let generation = SavedField.deleted.rawValue
            if winner.fields[generation]?.changedAt == record.fields[generation]?.changedAt {
                entries[record.id.syncBytes, default: .init()].extras = incoming.extras
            }
        }
        try metadata.save(entries)
        try replace(combined)
        let affected = Set(items.map(\.id))
        var result: [SyncLocalItem] = []
        for record in combined.values where affected.contains(record.id.syncBytes) {
            if let item = try offered(record) { result.append(item) }
        }
        return SyncMergeResult(items: result)
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        var entries = metadata.entries
        entries[item.id, default: .init()].settle(try versions(parse(item).record))
        try metadata.save(entries)
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) throws(SyncError) {
        let remote = try items.map { item throws(SyncError) in try parse(item) }
        var next = byID(remote.map(\.record))
        for local in store.savedForSync {
            let id = local.id.syncBytes
            var changes = try (metadata.entries[id] ?? .init()).localChanges(versions(local), baseline: baselines[id])
            if let successor = next[local.id] {
                let audio = SavedField.hasAudio.rawValue
                if local.kind == .meeting, local.hasAudio, successor.fields[audio] == nil {
                    changes.insert(audio)
                }
                next[local.id] = local.rebasing(onto: successor, changes: changes)
            } else if changes.contains("createdAt") {
                next[local.id] = local
            }
        }
        var entries: [Data: SyncMetadata.Entry] = [:]
        for incoming in remote {
            let id = incoming.record.id.syncBytes
            entries[id, default: .init()].settle(try versions(incoming.record))
            entries[id, default: .init()].extras = incoming.extras
        }
        try replace(next)
        try metadata.save(entries)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) async throws(SyncError) -> Bool {
        // A file name this build does not know belongs to a kind it cannot show, so there is nothing to fetch.
        guard let file = SavedRecord.FileName(rawValue: name) else { return true }
        guard content.length <= Self.maxBytes(file) else { throw .invalidFileDescriptor }
        return await store.hasSavedFile(id: try UUID(syncBytes: recordID), name: file, length: content.length,
                                        sha256: content.sha256)
    }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent)
        throws(SyncError) {
        guard let kind = SavedRecord.FileName(rawValue: name), content.length <= Self.maxBytes(kind) else {
            throw .invalidFileDescriptor
        }
        do { try store.receiveSavedFile(at: file, id: UUID(syncBytes: recordID), name: kind) }
        catch let error as SyncError { throw error }
        catch { throw .inputOutput }
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) throws(SyncError) -> URL {
        guard let file = SavedRecord.FileName(rawValue: name), item.fileNames.contains(name) else {
            throw .invalidFileDescriptor
        }
        do { return try store.savedFileForUpload(id: UUID(syncBytes: item.id), name: file) }
        catch let error as SyncError { throw error }
        catch { throw .inputOutput }
    }

    /// A page's text and a meeting's transcript have fixed limits. A file's limit is the server's, which the
    /// engine checks before it downloads.
    private static func maxBytes(_ file: SavedRecord.FileName) -> UInt64 {
        switch file {
        case .text: UInt64(SavedRecord.maxPageTextBytes)
        case .transcript: UInt64(SavedRecord.maxTranscriptBytes)
        case .content: .max
        }
    }

    private struct Parsed {
        let record: SavedRecord
        /// Keys this build does not know, kept so a rewrite loses nothing.
        let extras: ItemObject
    }

    private func parse(_ item: SyncIncomingItem) throws(SyncError) -> Parsed {
        let object = try decodeItem(ItemObject.self, item.json)
        guard case .object(let saved)? = object["saved"], case .string(let kind)? = saved["kind"], !kind.isEmpty,
              let created = saved["createdAt"] else { throw .invalidRecord }
        let createdAt = try decodeItem(ItemTime.self, encodeItem(created)).date
        var fields: [String: LauncherField<ItemJSON>] = [:]
        var attributes: [String: ItemJSON] = [:]
        var nested: ItemObject = [:]
        for (key, value) in saved where key != "kind" && key != "createdAt" {
            guard case .object(let body) = value, let clock = body["changedAt"] else {
                attributes[key] = value
                continue
            }
            let time = try decodeItem(ItemTime.self, encodeItem(clock))
            fields[key] = .init(value: body["value"] ?? .null, changedAt: time.date)
            let extra = body.filter { $0.key != "value" && $0.key != "changedAt" }
            if !extra.isEmpty { nested[key] = .object(extra) }
        }
        var extras = object.filter { $0.key != "saved" }
        if !nested.isEmpty { extras["saved"] = .object(nested) }
        let record = SavedRecord(id: try UUID(syncBytes: item.id), kindName: kind, createdAt: createdAt,
                                 fields: fields, attributes: attributes)
        // A known kind names only the files it carries, and a deleted record names none.
        if record.kind != nil, !Set(item.files.keys).isSubset(of: Set(record.fileNames.map(\.rawValue))) {
            throw .invalidFileDescriptor
        }
        return Parsed(record: record, extras: extras)
    }

    /// The record as an item, or `nil` while a file it carries is not on this device: the envelope cannot be
    /// written without it, and the record is offered again once the file is here.
    private func offered(_ record: SavedRecord) throws(SyncError) -> SyncLocalItem? {
        for name in record.fileNames where (try? store.savedFileForUpload(id: record.id, name: name)) == nil {
            return nil
        }
        let id = record.id.syncBytes
        let entry = metadata.entries[id]
        let deletion = try versions(record)[SavedField.deleted.rawValue]
        let isNewDeletion = record.isDeleted && entry?.settled[SavedField.deleted.rawValue] != deletion
        var extras = isNewDeletion ? [:] : entry?.extras ?? [:]
        var fieldExtras: ItemObject = [:]
        if case .object(let nested)? = extras["saved"] {
            fieldExtras = nested
            for (old, key) in [("opened", SavedField.openedAt.rawValue), ("dismissed", SavedField.dismissedAt.rawValue)] {
                if case .object(let previous)? = fieldExtras.removeValue(forKey: old) {
                    if case .object(let canonical)? = fieldExtras[key] {
                        fieldExtras[key] = .object(canonical.addingUnknown(previous))
                    } else {
                        fieldExtras[key] = .object(previous)
                    }
                }
            }
            extras["saved"] = .object(fieldExtras)
        }
        let json = try encodeItem(Self.object(record).addingUnknown(extras))
        let deferredFile: SyncLocalItem.DeferredFile?
        if let withoutAudio = record.deferringMeetingAudio() {
            if fieldExtras.removeValue(forKey: SavedField.hasAudio.rawValue) != nil {
                extras["saved"] = .object(fieldExtras)
            }
            let jsonWithoutAudio = try encodeItem(Self.object(withoutAudio).addingUnknown(extras))
            deferredFile = .init(name: SavedRecord.FileName.content.rawValue, json: jsonWithoutAudio,
                                 newestChange: withoutAudio.newestChange)
        } else {
            deferredFile = nil
        }
        return try SyncLocalItem(id: id, json: json, fileNames: Set(record.fileNames.map(\.rawValue)),
                                 newestChange: record.newestChange, deferredFile: deferredFile)
    }

    /// The record as the `saved` item the envelope carries.
    nonisolated static func object(_ record: SavedRecord) throws(SyncError) -> ItemObject {
        var saved = record.attributes
        saved["kind"] = .string(record.kindName)
        saved["createdAt"] = .integer(try ItemTime(record.createdAt).milliseconds)
        for (key, field) in record.fields {
            saved[key] = .object(["value": field.value,
                                  "changedAt": .integer(try ItemTime(field.changedAt).milliseconds)])
        }
        return ["saved": .object(saved)]
    }

    private func versions(_ record: SavedRecord) throws(SyncError) -> [String: FieldVersion] {
        let created = try ItemTime(record.createdAt)
        var result = ["createdAt": try FieldVersion(created, at: created)]
        for (key, field) in record.fields { result[key] = try FieldVersion(field.value, at: ItemTime(field.changedAt)) }
        return result
    }

    private func replace(_ records: [UUID: SavedRecord]) throws(SyncError) {
        guard records != byID(store.savedForSync) else { return }
        do { try store.replaceSavedForSync(Array(records.values)) }
        catch { throw .inputOutput }
    }

    private func byID(_ records: [SavedRecord]) -> [UUID: SavedRecord] {
        Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }
}
