// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

@MainActor
public final class ClipsAdapter: SyncCollectionAdapter {
    public nonisolated let collection: RecordCollection = .clips
    private let store: any SyncableStore
    private let sourceStore: (any ClipSourceSyncStore)?
    private let metadata: SyncMetadata
    private let richUpload: URL
    private var preparationIssues: [UUID: SyncWaitingReason] = [:]

    public init(store: any SyncableStore, sourceStore: (any ClipSourceSyncStore)? = nil,
                metadataDirectory: URL) throws(SyncError) {
        self.store = store
        self.sourceStore = sourceStore ?? (store as? any ClipSourceSyncStore)
        metadata = try SyncMetadata(directory: metadataDirectory, collection: .clips)
        richUpload = metadataDirectory.appendingPathComponent("rich-upload.plist")
    }

    public func keepOnThisDevice(_ ids: Set<UUID>) throws(SyncError) {
        try removePreparedRichFile()
        var entries = metadata.entries
        for item in store.itemsForSync() where ids.contains(item.id) && !item.isDeleted {
            entries[item.id.syncBytes, default: .init()].keptAt = try ItemTime(item.modifiedAt)
        }
        try metadata.save(entries)
    }

    public func canSend(_ item: ClipboardItem) throws(SyncError) -> Bool {
        guard !item.isDeleted else { return false }
        return try !explicitlyKept(item)
    }

    public func localItems() throws(SyncError) -> [SyncLocalItem] {
        try removePreparedRichFile()
        let local = try canonicalLocal()
        try retainDeletions(local)
        let sources = sourceStore?.sourcesForSync
        preparationIssues = [:]
        let items = local.compactMap { prepare($0, sources: sources) }
        reportWaiting()
        return items
    }

    public func localItem(id: Data) throws(SyncError) -> SyncLocalItem? {
        let uuid = try UUID(syncBytes: id)
        let local = store.itemsForSync().filter { $0.id == uuid }
        let retained = metadata.entries[id]?.deletion.map { [ClipWire.tombstone(uuid, at: $0.date)] } ?? []
        guard let item = ClipboardMerge.reconcile(local, retained).first else { return nil }
        return prepare(item, sources: sourceStore?.sourcesForSync)
    }

    public func newestChange(in item: SyncIncomingItem) throws(SyncError) -> Date {
        let wire = try decode(item)
        guard let newest = wire.newestChange else { throw .invalidRecord }
        return newest.date
    }

    public func rotationDisposition(for id: Data) throws(SyncError) -> SyncRotationDisposition {
        let uuid = try UUID(syncBytes: id)
        if let clip = store.itemsForSync().first(where: { $0.id == uuid }) {
            return try explicitlyKept(clip) || isBlank(clip) ? .omit : .requireLocal
        }
        return metadata.entries[id]?.keptAt == nil ? .useServerCopy : .omit
    }

    public func itemForUpload(_ item: SyncLocalItem, preserving remote: SyncIncomingItem)
        throws(SyncError) -> SyncLocalItem {
        let remoteWire = try decode(remote)
        guard let source = remoteWire.clip?.source else { return item }
        let remoteJSON = try decodeItem(ItemObject.self, remote.json)
        guard case .object(let remoteClip) = remoteJSON["clip"], let rawSource = remoteClip["source"] else {
            return item
        }
        var json = try decodeItem(ItemObject.self, item.json)
        guard case .object(var clip) = json["clip"] else { return item }
        clip["source"] = rawSource
        json["clip"] = .object(clip)
        return try SyncLocalItem(id: item.id, json: encodeItem(json), fileNames: item.fileNames,
                                 newestChange: max(item.newestChange, source.changedAt.date))
    }

    public func merge(_ items: [SyncIncomingItem]) async throws(SyncError) -> SyncMergeResult {
        let previous = try canonicalLocal()
        let previousByID = byID(previous)
        let remote = try items.map { item throws(SyncError) in try resolve(item, local: previousByID) }
        var excluded = Set<ClipboardItem.ID>()
        for item in previous where try explicitlyKept(item) { excluded.insert(item.id) }
        let eligible = remote.filter { !excluded.contains($0.item.id) }
        let proposed = reconcile(previous, with: eligible)
        let winners = byID(proposed)
        let retries = Set(remote.filter { value in
            guard let winner = winners[value.item.id], !winner.isDeleted, !excluded.contains(winner.id) else { return false }
            return value.missing.contains { file, reference in
                filename(file, in: winner) == reference.filename
            }
        }.map { $0.item.id })

        let candidates = eligible.filter { !retries.contains($0.item.id) }
        let known = Set(previous.map(\.id))
        let arrivals = Set(candidates.filter { !$0.item.isDeleted && !known.contains($0.item.id) }.map { $0.item.id })
        let pending = (store as? any PendingDeletionReporting)?.pendingDeletionIDs ?? []
        let canonical = reconcile(previous, with: candidates)
        let merged = ClipboardMerge.collapsingCrossDeviceDuplicates(canonical, arrivals: arrivals,
                                                                     pendingDeleteIDs: pending.union(excluded))
        var sources = sourceStore?.sourcesForSync
        var entries = metadata.entries
        let mergedByID = byID(merged)
        for value in candidates {
            let id = value.item.id
            guard let winner = mergedByID[id] else { continue }
            let fields = try value.wire.versions()
            var entry = entries[id.syncBytes] ?? .init()
            let localFields = try previousByID[id].map { clip throws(SyncError) in
                try ClipWire(clip, source: sourceStore?.sourcesForSync?.entry(for: id)).versions()
            } ?? [:]
            entry.receive(fields, local: localFields)
            if winner.isDeleted == value.item.isDeleted {
                entry.extras = value.extras
            }
            if winner.isDeleted {
                if value.item.isDeleted { entry.extras.removeValue(forKey: "clip") }
                else { entry.extras = [:] }
            } else if !value.item.isDeleted {
                if let source = value.wire.clip?.source { sources?.merge(source.local, for: id) }
                let wire = try ClipWire(winner, source: nil)
                if entry.unanswered["capture"] == nil,
                   var receipt = try wire.versions()["capture"], receipt.fingerprint == fields["capture"]?.fingerprint,
                   sameFiles(winner, value.item) {
                    receipt.time = max(receipt.time, fields["capture"]?.time ?? receipt.time)
                    entry.settle(["capture": receipt])
                }
            }
            entries[id.syncBytes] = entry
        }
        for item in merged where item.isDeleted && !excluded.contains(item.id) {
            guard let deletedAt = item.deletedAt else { continue }
            let id = item.id.syncBytes
            if previousByID[item.id]?.deletedAt == nil, mergedByID[item.id]?.isDeleted == true {
                entries[id, default: .init()].settle(try ClipWire(item, source: nil).versions())
            }
            entries[id, default: .init()].deletion = try ItemTime(deletedAt)
        }
        for item in merged where !item.isDeleted { entries[item.id.syncBytes]?.deletion = nil }
        try metadata.save(entries)
        try saveSources(sources, for: merged)
        try await apply(merged)
        let affected = Set(items.map(\.id))
        let result = try localItems().filter { affected.contains($0.id) }
        return SyncMergeResult(items: result, retryIDs: Set(retries.map(\.syncBytes)))
    }

    public func acknowledge(_ item: SyncIncomingItem, at position: UInt64) throws(SyncError) {
        let wire = try decode(item)
        if item.files["rich"] != nil { try removePreparedRichFile() }
        var entries = metadata.entries
        entries[item.id, default: .init()].settle(try wire.versions())
        try metadata.save(entries)
    }

    public func hasFile(recordID: Data, name: String, content: SyncFileContent) throws(SyncError) -> Bool {
        guard let file = ClipFile(rawValue: name), content.length <= UInt64(file.kind.maximumBytes) else {
            throw .invalidFileDescriptor
        }
        let id = try UUID(syncBytes: recordID)
        let local = store.itemsForSync().first { $0.id == id && !$0.isDeleted }
        return try existingFile(file, id: recordID, content: content, local: local) != nil
    }

    public func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent)
        async throws(SyncError) {
        guard let field = ClipFile(rawValue: name) else { throw .invalidFileDescriptor }
        let reference = try field.reference(id: recordID, content: content)
        guard field.matches(file, content: content) else { throw .fileHashMismatch }
        let bytes: Data
        do { bytes = try await SyncBlobStorage.read(from: file, maxBytes: reference.maximumBytes) }
        catch { throw .inputOutput }
        if field == .rich, try ClipFile.richRepresentations(bytes) != bytes { throw .invalidFileDescriptor }
        do {
            try await store.writeBlob(bytes, reference: reference)
        } catch { throw .inputOutput }
    }

    public func fileForUpload(named name: String, in item: SyncLocalItem) async throws(SyncError) -> URL {
        guard let file = ClipFile(rawValue: name), item.fileNames.contains(name) else { throw .invalidFileDescriptor }
        let id = try UUID(syncBytes: item.id)
        guard let current = store.itemsForSync().first(where: { $0.id == id && !$0.isDeleted }),
              let snapshot = try offered(current, sources: sourceStore?.sourcesForSync), snapshot == item,
              let reference = try ClipFile.references(current)[file],
              let url = store.blobURL(for: reference), FileManager.default.fileExists(atPath: url.path) else {
            throw .inputOutput
        }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize,
                  size <= reference.maximumBytes else { throw SyncError.invalidFileDescriptor }
        } catch let error as SyncError { throw error }
        catch { throw .inputOutput }
        guard file == .rich else { return url }
        let data: Data
        do { data = try await SyncBlobStorage.read(from: url, maxBytes: reference.maximumBytes) }
        catch { throw .inputOutput }
        let allowed = try ClipFile.richRepresentations(data)
        if allowed == data { return url }
        do { try ServerSyncDisk.write(allowed, to: richUpload) }
        catch { throw .inputOutput }
        return richUpload
    }

    public func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) async throws(SyncError) {
        let current = try canonicalLocal()
        let remote = try items.map { item throws(SyncError) in try resolve(item, local: byID(current)) }
        guard remote.allSatisfy({ $0.missing.isEmpty }) else { throw .inputOutput }
        var next = byID(remote.map(\.item))
        let oldSources = sourceStore?.sourcesForSync
        var sources = oldSources.map { _ in ClipSourceStore() }
        var entries: [Data: SyncMetadata.Entry] = [:]
        for value in remote {
            let id = value.item.id
            if let source = value.wire.clip?.source { sources?.merge(source.local, for: id) }
            entries[id.syncBytes] = try .init(settled: value.wire.versions(), extras: value.extras,
                                             deletion: value.wire.deletedAt)
        }
        for item in current {
            let id = item.id
            let entry = metadata.entries[id.syncBytes] ?? .init()
            let source = oldSources?.entry(for: id)
            if try explicitlyKept(item) {
                next[id] = item
                entries[id.syncBytes, default: .init()].keptAt = entry.keptAt
                if let source { sources?.merge(source, for: id) }
                continue
            }
            guard !isBlank(item), let wire = try? ClipWire(item, source: source) else { continue }
            let changes = try entry.localChanges(wire.versions(), baseline: baselines[id.syncBytes])
            if let winner = try rebase(item, wire: wire, onto: next[id], changes: changes) {
                next[id] = winner
                if !winner.isDeleted, changes.contains("source"), let source { sources?.merge(source, for: id) }
            }
        }
        let replacement = ClipboardMerge.reconcile(Array(next.values), [])
        for clip in replacement {
            entries[clip.id.syncBytes]?.deletion = try clip.deletedAt.map { date throws(SyncError) in try ItemTime(date) }
        }
        try saveSources(sources, for: replacement)
        try await apply(replacement)
        try metadata.save(entries)
        try retainDeletions(replacement)
    }

    func reportWaiting(_ other: [UUID: SyncWaitingReason] = [:]) {
        let waiting = preparationIssues.merging(other) { _, latest in latest }
        (store as? any SyncIssueReporting)?.markClipsWaiting(waiting.map { SyncWaitingClip(id: $0, reason: $1) }
            .sorted { $0.id.uuidString < $1.id.uuidString })
    }

    private func rebase(_ local: ClipboardItem, wire: ClipWire, onto remote: ClipboardItem?, changes: Set<String>)
        throws(SyncError) -> ClipboardItem? {
        if local.isDeleted {
            guard changes.contains("deletedAt") else { return remote }
            return ClipboardMerge.reconcile([local], remote.map { [$0] } ?? []).first
        }
        guard let live = wire.clip else { return remote }
        let changedCapture = changes.contains("timestamp") && changes.contains("capture")
        guard let remote, !remote.isDeleted else {
            guard changedCapture else { return remote }
            return ClipboardMerge.reconcile([local], remote.map { [$0] } ?? []).first
        }
        let content = changedCapture ? local : remote
        var fields = try LiveClip(content, source: nil)
        if changes.contains("timestamp") { fields.timestamp = try ItemTime(max(content.timestamp, local.timestamp)) }
        var candidate = fields.item(id: local.id, references: try ClipFile.references(content))
        var clocks = remote.annotationClocks ?? AnnotationClocks(allAt: remote.modifiedAt)
        let localClocks = live.effectiveClocks
        if changes.contains("pin"), localClocks.pinnedAt.date > clocks.pinnedAt {
            candidate.isPinned = local.isPinned
            clocks.pinnedAt = localClocks.pinnedAt.date
        } else { candidate.isPinned = remote.isPinned }
        if changes.contains("bookmark"), localClocks.bookmarkedAt.date > clocks.bookmarkedAt {
            candidate.isBookmarked = local.isBookmarked
            clocks.bookmarkedAt = localClocks.bookmarkedAt.date
        } else { candidate.isBookmarked = remote.isBookmarked }
        if changes.contains("tags"), localClocks.tagsAt.date > clocks.tagsAt {
            candidate.tags = local.tags
            clocks.tagsAt = localClocks.tagsAt.date
        } else { candidate.tags = remote.tags }
        if candidate.annotationClocks != nil || remote.annotationClocks != nil || clocks != AnnotationClocks(allAt: remote.modifiedAt) {
            candidate.annotationClocks = clocks
        }
        if !changes.isDisjoint(with: ["pin", "bookmark", "tags", "timestamp"]) {
            candidate.modifiedAt = max(candidate.modifiedAt, local.modifiedAt)
        }
        if !changes.contains("enrichment") {
            candidate.aiTags = remote.aiTags
            candidate.aiTitle = remote.aiTitle
            candidate.aiEnrichedAt = remote.aiEnrichedAt
        } else {
            candidate.aiTags = local.aiTags
            candidate.aiTitle = local.aiTitle
            candidate.aiEnrichedAt = local.aiEnrichedAt
        }
        return ClipboardMerge.reconcile([candidate], [remote]).first
    }

    private struct Resolved {
        let wire: ClipWire
        let item: ClipboardItem
        let missing: [ClipFile: SyncBlobReference]
        let extras: ItemObject
    }

    private func resolve(_ incoming: SyncIncomingItem, local: [UUID: ClipboardItem]) throws(SyncError) -> Resolved {
        let id = try UUID(syncBytes: incoming.id)
        let wire = try decode(incoming)
        var references: [ClipFile: SyncBlobReference] = [:]
        var missing: [ClipFile: SyncBlobReference] = [:]
        for (name, content) in incoming.files {
            guard let field = ClipFile(rawValue: name) else { throw .invalidFileDescriptor }
            let reference = try field.reference(id: incoming.id, content: content)
            if let existing = try existingFile(field, id: incoming.id, content: content, local: local[id]) {
                references[field] = existing
            } else {
                guard incoming.unavailableFiles.contains(name) else { throw .inputOutput }
                references[field] = reference
                missing[field] = reference
            }
        }
        return try Resolved(wire: wire, item: wire.item(id: id, references: references), missing: missing,
                            extras: ClipWire.extras(in: incoming.json))
    }

    private func decode(_ item: SyncIncomingItem) throws(SyncError) -> ClipWire {
        let wire = try decodeItem(ClipWire.self, item.json)
        guard (wire.deletedAt == nil) != (wire.clip == nil) else { throw .invalidRecord }
        let files = wire.clip?.files ?? []
        if let clip = wire.clip {
            guard (!clip.hasTextFile || clip.type == .text), (!clip.hasImageFile || clip.type == .image),
                  (!clip.hasRichFile || clip.hasRichContent) else { throw .invalidFileDescriptor }
        }
        guard Set(files.map(\.rawValue)) == Set(item.files.keys) else { throw .invalidFileDescriptor }
        return wire
    }

    private func prepare(_ item: ClipboardItem, sources: ClipSourceStore?) -> SyncLocalItem? {
        do throws(SyncError) { return try offered(item, sources: sources) }
        catch {
            preparationIssues[item.id] = error == .inputOutput ? .contentFileMissing : .contentInvalid
            return nil
        }
    }

    private func offered(_ item: ClipboardItem, sources: ClipSourceStore?) throws(SyncError) -> SyncLocalItem? {
        guard try !explicitlyKept(item), !isBlank(item) else { return nil }
        let id = item.id.syncBytes
        let wire = try ClipWire(item, source: sources?.entry(for: item.id))
        let files = wire.clip?.files ?? []
        for field in files {
            let reference = try ClipFile.references(item)[field]
            guard let reference, let url = store.blobURL(for: reference),
                  FileManager.default.fileExists(atPath: url.path) else { throw .inputOutput }
        }
        let entry = metadata.entries[id]
        var extras = entry?.extras ?? [:]
        if let deletedAt = wire.deletedAt {
            if entry?.settled["deletedAt"]?.time == deletedAt { extras.removeValue(forKey: "clip") }
            else { extras = [:] }
        }
        if wire.clip?.source == nil, case .object(var fields) = extras["clip"] {
            fields.removeValue(forKey: "source")
            extras["clip"] = .object(fields)
        }
        if wire.clip?.annotationClocks == nil, case .object(var fields) = extras["clip"] {
            fields.removeValue(forKey: "annotationClocks")
            extras["clip"] = .object(fields)
        }
        let known = try decodeItem(ItemObject.self, encodeItem(wire))
        let json = try encodeItem(known.addingUnknown(extras))
        guard let newest = wire.newestChange else { throw .invalidRecord }
        let preserveSource = !item.isDeleted && sources == nil && metadata.entries[id]?.settled["source"] != nil
        return try SyncLocalItem(id: id, json: json, fileNames: Set(files.map(\.rawValue)), newestChange: newest.date,
                                 needsRemoteItemForUpload: preserveSource)
    }

    private func explicitlyKept(_ item: ClipboardItem) throws(SyncError) -> Bool {
        if item.isDeleted { return false }
        return try metadata.entries[item.id.syncBytes]?.keptAt == ItemTime(item.modifiedAt)
    }

    private func isBlank(_ item: ClipboardItem) -> Bool {
        !item.isDeleted && item.type == .text && item.textFilename == nil
            && (item.textContent ?? "").isEmpty && (item.ocrText ?? "").isEmpty
    }

    private func existingFile(_ file: ClipFile, id: Data, content: SyncFileContent, local: ClipboardItem?)
        throws(SyncError) -> SyncBlobReference? {
        let cached = try file.reference(id: id, content: content)
        if file.matches(store.blobURL(for: cached), content: content) { return cached }
        if let local, let existing = SyncBlobReference(filename: filename(file, in: local), kind: file.kind),
           file.matches(store.blobURL(for: existing), content: content) { return existing }
        return nil
    }

    private func filename(_ file: ClipFile, in item: ClipboardItem) -> String? {
        switch file {
        case .image: item.imageFilename
        case .text: item.textFilename
        case .rich: item.richFilename
        }
    }

    private func sameFiles(_ a: ClipboardItem, _ b: ClipboardItem) -> Bool {
        a.imageFilename == b.imageFilename && a.textFilename == b.textFilename && a.richFilename == b.richFilename
    }

    private func byID(_ clips: [ClipboardItem]) -> [UUID: ClipboardItem] {
        Dictionary(clips.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    private func reconcile(_ local: [ClipboardItem], with incoming: [Resolved]) -> [ClipboardItem] {
        let remote = incoming.map(\.item)
        let live = byID(remote.filter { !$0.isDeleted && !isBlank($0) })
        let retained = local.filter { item in
            guard isBlank(item), let replacement = live[item.id] else { return true }
            return replacement.modifiedAt < item.modifiedAt
        }
        return ClipboardMerge.reconcile(retained, remote)
    }

    private func canonicalLocal() throws(SyncError) -> [ClipboardItem] {
        let current = store.itemsForSync()
        var retained: [ClipboardItem] = []
        for (id, entry) in metadata.entries {
            if let date = entry.deletion {
                retained.append(try ClipWire.tombstone(UUID(syncBytes: id), at: date.date))
            }
        }
        return ClipboardMerge.reconcile(current, retained)
    }

    private func retainDeletions(_ items: [ClipboardItem]) throws(SyncError) {
        var entries = metadata.entries
        for item in items where item.isDeleted || entries[item.id.syncBytes]?.deletion != nil {
            entries[item.id.syncBytes, default: .init()].deletion =
                try item.deletedAt.map { date throws(SyncError) in try ItemTime(date) }
        }
        try metadata.save(entries)
    }

    private func saveSources(_ sources: ClipSourceStore?, for items: [ClipboardItem]) throws(SyncError) {
        guard var sources, let sourceStore else { return }
        _ = sources.keepOnly(Set(ClipboardMerge.visible(items).map(\.id)))
        guard sources != sourceStore.sourcesForSync else { return }
        do { try sourceStore.replaceSourcesForSync(sources) }
        catch { throw .inputOutput }
    }

    private func removePreparedRichFile() throws(SyncError) {
        do { try FileManager.default.removeItem(at: richUpload) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        catch { throw .inputOutput }
    }

    private func apply(_ clips: [ClipboardItem]) async throws(SyncError) {
        do { try await store.applyReconciledAwaitingDurability(clips) }
        catch { throw .inputOutput }
    }
}
