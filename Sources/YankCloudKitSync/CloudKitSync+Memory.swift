// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CloudKit
import Foundation
#if SWIFT_PACKAGE
import YankCore
#endif

@MainActor
final class CloudKitMemorySync {
    private static let zoneID = CKRecordZone.ID(zoneName: "YankMemoryZone", ownerName: CKCurrentUserDefaultName)
    private static let payloadKey = "encEntry"
    private static let recordType = "HistoryMemory"
    private static let batchSize = 100
    private static let conflictAttempts = 3

    private let database: any CloudKitDatabase
    private weak var memory: (any HistoryMemorySyncStore)?
    private let work: CloudKitSyncWork
    private var observer: NSObjectProtocol?
    private var databaseToken: CKServerChangeToken?
    private var needsReconciliation = true
    private var zoneReady = false
    private(set) var status = SyncStatus.syncing

    init(database: any CloudKitDatabase, memory: any HistoryMemorySyncStore, work: CloudKitSyncWork) {
        self.database = database
        self.memory = memory
        self.work = work
        observer = NotificationCenter.default.addObserver(
            forName: .yankMemoryLibraryChanged, object: memory, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(force: true) }
        }
    }

    func stop() {
        work.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    func schedule(force: Bool = false) {
        needsReconciliation = needsReconciliation || force
        work.schedule({ [weak self] in try await self?.sync() }, onFailure: { [weak self] error in
            self?.status = .failed(message: CloudKitSyncFailureClassifier.classify(error).message)
            syncLog.error("History memory sync failed: \(error.localizedDescription, privacy: .public)")
        })
    }

    private func sync() async throws {
        guard let memory else { return }
        do {
            try await readDatabaseChanges()
            guard needsReconciliation else { return }
            needsReconciliation = false
            try await memory.prepareMemoryForCloudSync()
            try Task.checkCancellation()
            if !zoneReady {
                try await database.ensureZone(Self.zoneID)
                try Task.checkCancellation()
                zoneReady = true
            }
            for _ in 0..<Self.conflictAttempts {
                if try await !reconcile(memory) {
                    status = .healthy(lastSynced: Date())
                    return
                }
            }
            throw CloudKitSyncError.partialRecordSaves(1)
        } catch {
            needsReconciliation = true
            let errors = (error as? CloudKitSyncWorkFailure)?.itemErrors ?? [error]
            if errors.contains(where: Self.lostZone) { zoneReady = false }
            throw error
        }
    }

    private func readDatabaseChanges() async throws {
        do {
            try await advanceDatabaseToken()
        } catch where databaseToken != nil && CloudKitSyncService.cloudKitErrorCode(of: error) == .changeTokenExpired {
            databaseToken = nil
            needsReconciliation = true
            try await advanceDatabaseToken()
        }
    }

    private func advanceDatabaseToken() async throws {
        while let page = try await database.fetchDatabaseChanges(since: databaseToken) {
            try Task.checkCancellation()
            needsReconciliation = needsReconciliation || page.zones.contains(Self.zoneID)
            databaseToken = page.token
            if !page.moreComing { break }
        }
    }

    private static func lostZone(_ error: any Error) -> Bool {
        let code = CloudKitSyncService.cloudKitErrorCode(of: error)
        return code == .zoneNotFound || code == .userDeletedZone
            || CloudKitEncryptedDataKeyReset.isReset(error)
            || CloudKitSyncFailureClassifier.partialErrors(of: error).contains(where: lostZone)
    }

    private func reconcile(_ memory: any HistoryMemorySyncStore) async throws -> Bool {
        var token: CKServerChangeToken?
        var records: [String: CKRecord] = [:]
        var skipped = Set<String>()
        var retryableReads: [any Error] = []
        repeat {
            try Task.checkCancellation()
            let page = try await database.fetchZoneChanges(Self.zoneID, since: token)
            try Task.checkCancellation()
            for failure in page.failedRecords {
                if Self.lostZone(failure.error) { throw failure.error }
                let kind = CloudKitSyncFailureClassifier.classify(failure.error).kind
                if kind == .offline || kind == .busy { retryableReads.append(failure.error) }
                records.removeValue(forKey: failure.recordName)
                skipped.insert(failure.recordName)
            }
            for record in page.changedRecords {
                let name = record.recordID.recordName
                records[name] = record
                skipped.remove(name)
            }
            for name in page.deletedRecordNames {
                records.removeValue(forKey: name)
                skipped.remove(name)
            }
            token = page.changeToken
            if !page.moreComing { break }
        } while true

        var remoteEntries: [UUID: HistoryMemoryRecord] = [:]
        let decoder = JSONDecoder()
        for (name, record) in records {
            guard record.recordType == Self.recordType,
                  let data = record.encryptedValues[Self.payloadKey] as? Data,
                  let entry = try? decoder.decode(CloudKitVersionedPayload<HistoryMemoryRecord>.self, from: data).entry,
                  name == Self.recordName(entry.id) else {
                skipped.insert(name)
                continue
            }
            remoteEntries[entry.id] = entry
        }
        if !skipped.isEmpty {
            syncLog.notice("Skipped \(skipped.count, privacy: .public) unreadable or unsupported memory records.")
        }

        let remote = HistoryMemoryLibrary(allRecords: Array(remoteEntries.values))
        let local = memory.memoryLibraryForSync
        let merged = HistoryMemoryLibrary.reconcile(local, remote)
        if merged != local {
            try await memory.replaceMemoryFromCloudSync(merged)
            try Task.checkCancellation()
        }

        let finalLibrary = memory.memoryLibraryForSync
        var pending: [CKRecord] = []
        let encoder = JSONEncoder()
        for entry in finalLibrary.allRecords where entry != remoteEntries[entry.id] {
            let name = Self.recordName(entry.id)
            guard !skipped.contains(name) else { continue }
            let data = try encoder.encode(CloudKitVersionedPayload(entry: entry))
            pending.append(Self.record(name: name, data: data, existing: records[name]))
        }

        var conflicted = false
        for batch in pending.chunked(into: Self.batchSize) {
            try Task.checkCancellation()
            let result = try await database.saveRecords(batch, savePolicy: .independentlyIfServerRecordUnchanged)
            try Task.checkCancellation()
            if result.encryptedDataKeyWasReset { zoneReady = false }
            if !result.failedRecordNames.isEmpty {
                throw CloudKitSyncWorkFailure(
                    cause: CloudKitSyncError.partialRecordSaves(result.failedRecordNames.count, result.failure),
                    itemErrors: result.itemErrors + retryableReads
                )
            }
            conflicted = conflicted || !result.conflictedRecordNames.isEmpty
        }
        if let failure = retryableReads.first {
            throw CloudKitSyncWorkFailure(cause: failure, itemErrors: retryableReads)
        }
        return conflicted
    }

    private static func recordName(_ id: UUID) -> String {
        "\(recordType)-\(id.uuidString)"
    }

    private static func record(name: String, data: Data, existing: CKRecord?) -> CKRecord {
        let record = existing ?? CKRecord(recordType: recordType, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
        record.encryptedValues[payloadKey] = data
        return record
    }
}
