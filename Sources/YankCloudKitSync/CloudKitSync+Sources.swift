// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CloudKit
import Foundation
#if SWIFT_PACKAGE
import YankCore
#endif

@MainActor
final class CloudKitSourceSync {
    private static let batchSize = 100

    private let database: any CloudKitDatabase
    private let zoneID: CKRecordZone.ID
    private weak var sources: (any ClipSourceSyncStore)?
    private weak var service: CloudKitSyncService?
    private let work: CloudKitSyncWork
    private let erasureKey: String
    private let defaults: UserDefaults
    private var observer: NSObjectProtocol?
    private var receipts: [UUID: ClipSourceStore.Entry] = [:]
    private var pending = Set<UUID>()
    private var tombstones: Set<UUID>
    private var needsReplay = true
    private var revision = 0

    init(
        database: any CloudKitDatabase, zoneID: CKRecordZone.ID, store: any SyncableStore,
        sources: any ClipSourceSyncStore, service: CloudKitSyncService, work: CloudKitSyncWork,
        erasureKey: String, defaults: UserDefaults
    ) {
        self.database = database
        self.zoneID = zoneID
        self.sources = sources
        self.service = service
        self.work = work
        self.erasureKey = erasureKey
        self.defaults = defaults
        self.tombstones = Set(defaults.stringArray(forKey: erasureKey)?.compactMap(UUID.init(uuidString:)) ?? [])
        observer = NotificationCenter.default.addObserver(
            forName: .yankClipSourcesChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.sources?.sourcesForSync == nil { self.replay() }
                self.schedule()
            }
        }
    }

    func stop() {
        work.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    func replay() {
        revision += 1
        needsReplay = true
        receipts.removeAll()
    }

    func enqueue(_ clips: [ClipboardItem]) {
        pending.formUnion(clips.lazy.filter { !$0.isDeleted }.map(\.id))
        enqueueTombstones(clips.lazy.filter(\.isDeleted).map(\.id))
    }

    func enqueueTombstones(_ ids: some Sequence<UUID>) {
        let previousCount = tombstones.count
        tombstones.formUnion(ids)
        if previousCount != tombstones.count { persistTombstones() }
    }

    private func persistTombstones() {
        if tombstones.isEmpty {
            defaults.removeObject(forKey: erasureKey)
        } else {
            defaults.set(tombstones.map(\.uuidString), forKey: erasureKey)
        }
    }

    func schedule() {
        work.schedule({ [weak self] in try await self?.sync() }, onFailure: { error in
            syncLog.error("Clip source sync failed: \(error.localizedDescription, privacy: .public)")
        })
    }

    private func sync() async throws {
        let revision = revision
        var errors: [any Error] = []
        do { try await sources?.prepareSourcesForCloudSync() }
        catch { errors.append(error) }
        try Task.checkCancellation()
        guard revision == self.revision else { return }
        let local = errors.isEmpty ? sources?.sourcesForSync : nil
        let eligible = local == nil ? [] : service?.sourceEligibleClipIDs() ?? []
        pending.formIntersection(eligible)
        receipts = receipts.filter { eligible.contains($0.key) }
        if let local {
            if needsReplay {
                pending.formUnion(eligible)
                needsReplay = false
            }
            pending.formUnion(eligible.filter { id in
                guard let entry = local.entry(for: id) else { return false }
                return receipts[id]?.matchesVersion(of: entry) != true
            })
        } else {
            needsReplay = true
        }
        let batches = pending.union(tombstones).sorted { $0.uuidString < $1.uuidString }.chunked(into: Self.batchSize)
        for batch in batches {
            try Task.checkCancellation()
            guard revision == self.revision else { return }
            let erasures = tombstones.intersection(batch)
            pending.subtract(batch)
            do {
                let failure = try await syncBatch(batch, revision: revision, readsSources: local != nil)
                guard revision == self.revision else { return }
                if let failure {
                    errors.append(failure)
                }
                let previousCount = tombstones.count
                tombstones.subtract(erasures.subtracting(pending))
                if previousCount != tombstones.count { persistTombstones() }
            } catch {
                pending.formUnion(batch)
                errors.append(error)
            }
        }
        if let first = errors.first {
            throw CloudKitSyncWorkFailure(
                cause: (first as? CloudKitSyncWorkFailure)?.cause ?? first,
                itemErrors: errors.flatMap { ($0 as? CloudKitSyncWorkFailure)?.itemErrors ?? [$0] }
            )
        }
    }

    private func syncBatch(
        _ ids: [UUID], revision: Int, readsSources: Bool
    ) async throws -> CloudKitSyncWorkFailure? {
        let key = ClipboardCloudMapping.Key.encSource
        let deletedAt = ClipboardCloudMapping.Key.deletedAt
        let names = ids.map(\.uuidString)
        let fetched = try await database.fetchRecords(for: names, in: zoneID, desiredKeys: [key, deletedAt])
        try Task.checkCancellation()
        guard revision == self.revision else { return nil }
        let returned = Set(fetched.records.map(\.recordID.recordName)).union(fetched.permanentlyMissingRecordNames)
        let missing = Set(names).subtracting(returned)
        let local = readsSources ? sources?.sourcesForSync : nil
        let eligible = local == nil ? [] : service?.sourceEligibleClipIDs() ?? []
        var merged = local
        var updates: [CKRecord] = []
        var savedEntries: [String: (UUID, ClipSourceStore.Entry)] = [:]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for record in fetched.records where record.recordType == ClipboardCloudMapping.recordType {
            let name = record.recordID.recordName
            let payload = record.encryptedValues[key]
            if record[deletedAt] != nil {
                if payload != nil, (payload as? Data)?.isEmpty != true {
                    record.encryptedValues[key] = Data()
                    updates.append(record)
                }
                continue
            }
            guard let id = UUID(uuidString: name), eligible.contains(id) else { continue }
            let entry = local?.entry(for: id)
            if let payload, (payload as? Data)?.isEmpty != true {
                guard let data = payload as? Data,
                      let remote = try? decoder.decode(CloudKitVersionedPayload<ClipSourceStore.Entry>.self, from: data).entry else {
                    if let entry { receipts[id] = entry }
                    syncLog.notice("Skipped an unreadable or unsupported encrypted clip source.")
                    continue
                }
                if entry.map({ ClipSourceStore.Entry.reconcile($0, remote).matchesVersion(of: remote) }) ?? true {
                    merged?.merge(remote, for: id)
                    savedEntries[name] = (id, remote)
                    continue
                }
            }
            guard let entry else { continue }
            record.encryptedValues[key] = try encoder.encode(CloudKitVersionedPayload(entry: entry))
            updates.append(record)
            savedEntries[name] = (id, entry)
        }

        if let merged, merged != local {
            try await sources?.replaceSourcesFromCloudSync(merged)
            try Task.checkCancellation()
            guard revision == self.revision else { return nil }
        }
        var failed = missing
        var itemErrors = fetched.itemErrors
        if !updates.isEmpty {
            let result = try await database.saveRecords(updates, savePolicy: .independentlyIfServerRecordUnchanged)
            try Task.checkCancellation()
            guard revision == self.revision else { return nil }
            failed.formUnion(result.failedRecordNames)
            failed.formUnion(result.conflictedRecordNames)
            itemErrors += result.itemErrors
        }
        for (name, (id, entry)) in savedEntries where !failed.contains(name) {
            receipts[id] = entry
        }
        guard !failed.isEmpty else { return nil }
        pending.formUnion(failed.compactMap(UUID.init(uuidString:)))
        return CloudKitSyncWorkFailure(
            cause: CloudKitSyncError.partialRecordFailures(failed.count), itemErrors: itemErrors
        )
    }
}
