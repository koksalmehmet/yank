// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncAccountRetirement: Equatable, Sendable {
    case moved(successor: Data?)
    case unknown
}

extension SyncAccountRetirement: Codable {}

public struct SyncAgreement: Codable, Equatable, Sendable {
    public let position: UInt64
    public let envelopeDigest: Data
    public let newestChange: Date
    public let files: [String: SyncFileDescriptor]
}

public enum SyncKeyChangeStage: String, Codable, Sendable {
    case prepared, frozen, snapshotSaved, successorCreated, snapshotUploaded, moved, awaitingRecoveryConfirmation, lost
    case abandoning
}

public struct SyncPendingKeyChange: Codable, Equatable, Sendable {
    public let successorID: Data
    public let snapshotPosition: UInt64?
    public let stage: SyncKeyChangeStage
    let moveRequested: Bool?

    public init(successorID: Data, snapshotPosition: UInt64?, stage: SyncKeyChangeStage) throws(SyncError) {
        try self.init(successorID: successorID, snapshotPosition: snapshotPosition, stage: stage, moveRequested: nil)
    }

    init(successorID: Data, snapshotPosition: UInt64?, stage: SyncKeyChangeStage, moveRequested: Bool?) throws(SyncError) {
        guard successorID.count == Wire.idSize else { throw .invalidLength }
        self.successorID = successorID
        self.snapshotPosition = snapshotPosition
        self.stage = stage
        self.moveRequested = moveRequested
    }

    var canAbandon: Bool {
        switch stage {
        case .prepared, .frozen, .snapshotSaved, .successorCreated, .abandoning: true
        case .snapshotUploaded: moveRequested == false
        case .moved, .awaitingRecoveryConfirmation, .lost: false
        }
    }
}

public protocol SyncSeedVault: Sendable {
    func store(_ seed: Data, for accountID: Data) async throws(SyncError)
    func load(for accountID: Data) async throws(SyncError) -> Data?
    func delete(for accountID: Data) async throws(SyncError)
    func deleteAll() async throws(SyncError)
}

public actor InMemorySyncSeedVault: SyncSeedVault {
    private var seeds: [Data: Data] = [:]

    public init() {}

    public func deleteAll() { seeds.removeAll() }

    public func store(_ seed: Data, for accountID: Data) throws(SyncError) {
        guard Wire.isKeyChainSize(seed.count), accountID.count == Wire.idSize else { throw .invalidLength }
        seeds[accountID] = seed
    }

    public func load(for accountID: Data) throws(SyncError) -> Data? {
        guard accountID.count == Wire.idSize else { throw .invalidLength }
        return seeds[accountID]
    }

    public func delete(for accountID: Data) throws(SyncError) {
        guard accountID.count == Wire.idSize else { throw .invalidLength }
        seeds.removeValue(forKey: accountID)
    }
}

public actor SyncState {
    public nonisolated let accountID: Data
    nonisolated let stagingDirectory: URL
    private let file: URL
    private var contents: Contents
    private var engineInUse = false

    public init(directory: URL, accountID: Data) throws(SyncError) {
        guard directory.isFileURL, accountID.count == Wire.idSize else { throw .invalidLength }
        self.accountID = accountID
        let accountDirectory = directory.appendingPathComponent(Wire.hex(accountID), isDirectory: true)
        stagingDirectory = accountDirectory.appendingPathComponent("files", isDirectory: true)
        file = accountDirectory.appendingPathComponent("state.json")
        do {
            try SyncDisk.createDirectory(accountDirectory)
            try SyncDisk.createDirectory(stagingDirectory)
            if FileManager.default.fileExists(atPath: file.path) {
                try SyncDisk.makePrivate(file)
                contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))
                guard contents.version == Int(Wire.version) else { throw SyncError.invalidVersion }
            } else {
                contents = Contents()
                try SyncDisk.write(JSONEncoder().encode(contents), to: file)
            }
        } catch let error as SyncError {
            throw error
        } catch {
            throw .inputOutput
        }
    }

    public var bookmark: UInt64 { contents.bookmark }
    public var retirement: SyncAccountRetirement? { contents.retirement }
    public var pendingKeyChange: SyncPendingKeyChange? { contents.keyChange }

    public func agreement(for id: SyncRecordID) -> SyncAgreement? { contents.records[id]?.agreement }

    public func rebaseBaselines(for collection: RecordCollection) -> [Data: SyncRebaseBaseline] {
        var baselines: [Data: SyncRebaseBaseline] = [:]
        for (id, record) in contents.records where id.collection == collection {
            baselines[id.id] = SyncRebaseBaseline(agreedThrough: record.agreement?.newestChange,
                                                   acceptedWrite: record.acceptedWrite)
        }
        return baselines
    }

    public func setPendingKeyChange(_ change: SyncPendingKeyChange?) throws(SyncError) {
        try update { $0.keyChange = change }
    }

    public func markRetired(_ retirement: SyncAccountRetirement) throws(SyncError) {
        guard contents.retirement == nil else { return }
        try update {
            $0.retirement = retirement
            $0.devices = $0.devices?.mapValues { $0.clearingPushRegistration(keepPreference: true) }
            $0.acknowledgedDevice = $0.acknowledgedDevice?.clearingPushRegistration(keepPreference: true)
            $0.authoredDeviceFields?.pushHandle = nil
            $0.pending = $0.pending.filter { $0.key.collection != .devices }
            $0.pushMessages.removeAll()
        }
    }

    public func claimPairingCode(_ id: Data, deadline: UInt64, now: UInt64) throws(SyncError) -> Bool {
        try claim(id, expires: deadline, now: now, in: \.pairingCodes)
    }

    public func pairingCodeDeadline(_ id: Data) -> UInt64? { contents.pairingCodes[id] }

    public func claimPushMessage(_ id: Data, expires: UInt64, now: UInt64) throws(SyncError) -> Bool {
        guard contents.retirement == nil else { return false }
        return try claim(id, expires: expires, now: now, in: \.pushMessages)
    }

    public func pushMessageExpiry(_ id: Data) -> UInt64? { contents.pushMessages[id] }

    private func claim(_ id: Data, expires: UInt64, now: UInt64,
                       in keyPath: WritableKeyPath<Contents, [Data: UInt64]>) throws(SyncError) -> Bool {
        guard id.count == Wire.idSize else { throw .invalidLength }
        guard expires > now, contents[keyPath: keyPath][id, default: 0] <= now else { return false }
        var next = contents
        next[keyPath: keyPath] = next[keyPath: keyPath].filter { $0.value > now }
        next[keyPath: keyPath][id] = expires
        try save(next)
        return true
    }

    func acquireEngine() -> Bool {
        guard !engineInUse else { return false }
        engineInUse = true
        return true
    }

    func releaseEngine() { engineInUse = false }

    func snapshot() -> Contents { contents }

    func update(_ change: @Sendable (inout Contents) -> Void) throws(SyncError) {
        var next = contents
        change(&next)
        try save(next)
    }

    private func save(_ next: Contents) throws(SyncError) {
        do {
            try SyncDisk.write(JSONEncoder().encode(next), to: file)
            contents = next
        } catch {
            throw .inputOutput
        }
    }

    struct Contents: Codable, Sendable {
        var version = Int(Wire.version)
        var bookmark: UInt64 = 0
        var records: [SyncRecordID: RecordState] = [:]
        var pending: [SyncRecordID: PendingWrite] = [:]
        var removals: Set<Data> = []
        var rejected: [SyncRecordID: RejectedWrite] = [:]
        var retirement: SyncAccountRetirement?
        var lastInventory: Date?
        var needsInventory = false
        var pairingCodes: [Data: UInt64] = [:]
        var keyChange: SyncPendingKeyChange?
        var pushMessages: [Data: UInt64] = [:]
        var devices: [Data: SyncDeviceRecord]?
        var authoredDeviceFields: SyncAuthoredDeviceFields?
        var acknowledgedDevice: SyncDeviceRecord?
        var rotationSnapshot: SyncRotationSnapshot?
        var rotationFiles: Set<Data>?
    }

    struct RecordState: Codable, Sendable {
        var agreement: SyncAgreement?
        var acceptedWrite: SyncAcceptedWrite?
    }

    struct PendingWrite: Codable, Sendable {
        let basePosition: UInt64?
        let digest: Data
        let newestChange: Date
        let files: [String: SyncFileDescriptor]
        let folder: UUID
        let uploads: [Data]
        let removals: Set<Data>
        let writeSalt: Data
        let ciphertext: Data
        let localDigest: Data

        var sealed: SealedSyncRecord { SealedSyncRecord(writeSalt: writeSalt, ciphertext: ciphertext) }
    }

    struct RejectedWrite: Codable, Equatable, Sendable {
        let localDigest: Data
        let maxFileBytes: UInt64
        let maxRecordBytes: UInt64
    }
}

enum SyncDisk {
    static func createDirectory(_ url: URL) throws {
        #if os(Windows)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        #endif
    }

    static func makePrivate(_ url: URL) throws {
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }

    static func emptyFile(_ url: URL) throws {
        #if os(Windows)
        let created = FileManager.default.createFile(atPath: url.path, contents: nil)
        #else
        let created = FileManager.default.createFile(atPath: url.path, contents: nil,
                                                    attributes: [.posixPermissions: 0o600])
        #endif
        guard created else { throw SyncError.inputOutput }
    }

    static func write(_ bytes: Data, to url: URL) throws {
        #if os(Windows)
        // Windows privacy is inherited from the application-private directory ACL.
        try bytes.write(to: url, options: .atomic)
        #else
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        try emptyFile(temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            try? handle.close()
            throw error
        }
        try handle.close()
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        #endif
    }
}
