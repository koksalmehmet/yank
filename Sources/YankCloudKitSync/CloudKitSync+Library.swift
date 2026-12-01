// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CloudKit
import Foundation
#if SWIFT_PACKAGE
import YankCore
#endif

struct CloudKitDatabaseChanges {
    let zones: Set<CKRecordZone.ID>
    let token: CKServerChangeToken
    let moreComing: Bool
}

struct CloudKitSyncWorkFailure: Error {
    let cause: any Error
    let itemErrors: [any Error]
}

@MainActor
final class CloudKitSyncWork {
    private let debounce: UInt64
    private let retries: [UInt64]
    private var task: Task<Void, Never>?
    private var requested = false

    init(debounce: UInt64, retries: [UInt64]) {
        self.debounce = debounce
        self.retries = retries
    }

    func schedule(
        _ run: @escaping @MainActor () async throws -> Void,
        onFailure: @escaping @MainActor (any Error) -> Void
    ) {
        requested = true
        guard task == nil else { return }
        task = Task { @MainActor [weak self, debounce, retries] in
            var delay = debounce
            var retry = retries.startIndex
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: delay)
                    self?.requested = false
                    try await run()
                    guard self?.requested == true else { break }
                    delay = debounce
                    retry = retries.startIndex
                } catch {
                    guard !Task.isCancelled else { break }
                    let partial = error as? CloudKitSyncWorkFailure
                    onFailure(partial?.cause ?? error)
                    guard retry < retries.endIndex else { break }
                    let errors = partial?.itemErrors ?? [error]
                    let suggested = errors.flatMap { [$0] + CloudKitSyncFailureClassifier.partialErrors(of: $0) }
                        .map { CloudKitSyncService.pushRetryDelayNanoseconds(for: $0, fallback: 0) }
                        .max() ?? 0
                    delay = suggested > 0 ? suggested : retries[retry]
                    retry += 1
                }
            }
            self?.task = nil
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

@MainActor
final class CloudKitLibrarySync {
    private static let zoneID = CKRecordZone.ID(zoneName: "YankLibraryZone", ownerName: CKCurrentUserDefaultName)
    private static let payloadKey = "encEntry"
    private static let snippetType = "LauncherSnippet"
    private static let quicklinkType = "LauncherQuicklink"
    private static let batchSize = 100
    private static let conflictAttempts = 3

    private let database: any CloudKitDatabase
    private weak var launcher: (any LauncherLibrarySyncStore)?
    private let work: CloudKitSyncWork
    private var observer: NSObjectProtocol?
    private var databaseToken: CKServerChangeToken?
    private var needsReconciliation = true
    private var zoneReady = false
    private(set) var status = SyncStatus.syncing

    init(database: any CloudKitDatabase, launcher: any LauncherLibrarySyncStore, work: CloudKitSyncWork) {
        self.database = database
        self.launcher = launcher
        self.work = work
        observer = NotificationCenter.default.addObserver(
            forName: .yankLauncherLibraryChanged, object: launcher, queue: .main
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
            syncLog.error("Launcher library sync failed: \(error.localizedDescription, privacy: .public)")
        })
    }

    private func sync() async throws {
        guard let launcher else { return }
        do {
            try await readDatabaseChanges()
            guard needsReconciliation else { return }
            needsReconciliation = false
            try await launcher.prepareLibraryForCloudSync()
            try Task.checkCancellation()
            if !zoneReady {
                try await database.ensureZone(Self.zoneID)
                try Task.checkCancellation()
                zoneReady = true
            }
            for _ in 0..<Self.conflictAttempts {
                if try await !reconcile(launcher) {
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

    private func reconcile(_ launcher: any LauncherLibrarySyncStore) async throws -> Bool {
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

        var snippets: [UUID: LauncherSnippet] = [:]
        var links: [UUID: LauncherQuicklink] = [:]
        let decoder = JSONDecoder()
        for (name, record) in records {
            guard let data = record.encryptedValues[Self.payloadKey] as? Data else {
                skipped.insert(name)
                continue
            }
            switch record.recordType {
            case Self.snippetType:
                if let snippet = try? decoder.decode(CloudKitVersionedPayload<LauncherSnippet>.self, from: data).entry,
                   name == Self.recordName(Self.snippetType, snippet.id) {
                    snippets[snippet.id] = snippet
                    continue
                }
            case Self.quicklinkType:
                if let link = try? decoder.decode(CloudKitVersionedPayload<LauncherQuicklink>.self, from: data).entry,
                   name == Self.recordName(Self.quicklinkType, link.id) {
                    links[link.id] = link
                    continue
                }
            default:
                break
            }
            skipped.insert(name)
        }
        if !skipped.isEmpty {
            syncLog.notice("Skipped \(skipped.count, privacy: .public) unreadable or unsupported launcher library records.")
        }

        let remote = LauncherLibrary(allSnippets: Array(snippets.values), allQuicklinks: Array(links.values))
        let local = launcher.libraryForSync
        let merged = LauncherLibrary.reconcile(local, remote)
        if merged != local {
            try await launcher.replaceLibraryFromCloudSync(merged)
            try Task.checkCancellation()
        }

        var pending: [CKRecord] = []
        let encoder = JSONEncoder()
        for snippet in merged.allSnippets where snippet != snippets[snippet.id] {
            let name = Self.recordName(Self.snippetType, snippet.id)
            guard !skipped.contains(name) else { continue }
            let data = try encoder.encode(CloudKitVersionedPayload(entry: snippet))
            pending.append(Self.record(Self.snippetType, name: name, data: data, existing: records[name]))
        }
        for link in merged.allQuicklinks where link != links[link.id] {
            let name = Self.recordName(Self.quicklinkType, link.id)
            guard !skipped.contains(name) else { continue }
            let data = try encoder.encode(CloudKitVersionedPayload(entry: link))
            pending.append(Self.record(Self.quicklinkType, name: name, data: data, existing: records[name]))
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

    private static func recordName(_ type: String, _ id: UUID) -> String {
        "\(type)-\(id.uuidString)"
    }

    private static func record(_ type: String, name: String, data: Data, existing: CKRecord?) -> CKRecord {
        let record = existing ?? CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
        record.encryptedValues[payloadKey] = data
        return record
    }
}

struct CloudKitVersionedPayload<Entry: Codable>: Codable {
    private enum Key: String, CodingKey { case version }
    private static var currentVersion: Int { 1 }
    let entry: Entry

    init(entry: Entry) { self.entry = entry }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if container.contains(.version), try container.decode(Int.self, forKey: .version) != Self.currentVersion {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "Unsupported encrypted record version.")
        }
        entry = try Entry(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try entry.encode(to: encoder)
    }
}
