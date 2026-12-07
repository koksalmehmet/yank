// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct SyncRotationSnapshot: Codable, Sendable {
    struct Record: Codable, Sendable {
        let id: SyncRecordID
        let digest: Data
        let newestChange: Date
        let files: [String: SyncFileDescriptor]
    }

    let folder: UUID
    let records: [Record]
    let sourceFiles: Set<Data>
    let obsoleteFiles: Set<Data>

    var fileIDs: Set<Data> { Set(records.flatMap { $0.files.values.map(\.id) }) }

    func directory(in state: SyncState) -> URL {
        Self.root(in: state).appendingPathComponent(folder.uuidString, isDirectory: true)
    }

    static func root(in state: SyncState) -> URL {
        state.stagingDirectory.appendingPathComponent("rotation", isDirectory: true)
    }
}

actor SyncFreezeLease {
    private let client: SyncServerClient
    private let keys: AccountKeys
    private let successor: Data
    private let cancellationRequested: @Sendable () async -> Bool
    private let clock = ContinuousClock()
    private var renewedAt: ContinuousClock.Instant?
    private static let interval: Duration = .seconds(20 * 60)

    init(_ access: SyncAccountAccess, successor: Data, cancellationRequested: @escaping @Sendable () async -> Bool = { false }) {
        client = access.client
        keys = access.keys
        self.successor = successor
        self.cancellationRequested = cancellationRequested
    }

    func renewIfDue() async throws(SyncEngineError) {
        if Task.isCancelled { throw .cancelled }
        if await cancellationRequested() { throw .cancelled }
        if let renewedAt, renewedAt.duration(to: clock.now) < Self.interval { return }
        let start = clock.now
        do { try await client.freeze(keys, successor: successor) }
        catch { throw .http(error) }
        renewedAt = start
    }
}

extension SyncAccountCoordinator {
    func releaseSharedLibraries() async throws(SyncError) {
        try await libraryAdapter?.releaseAfterAccountSuccession()
    }
}
