// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncLocalItem: Equatable, Sendable {
    public let id: Data
    public let json: Data
    public let fileNames: Set<String>
    public let newestChange: Date
    public let needsRemoteItemForUpload: Bool

    public init(id: Data, json: Data, fileNames: Set<String> = [], newestChange: Date,
                needsRemoteItemForUpload: Bool = false) throws(SyncError) {
        guard id.count == Wire.idSize, newestChange.timeIntervalSinceReferenceDate.isFinite else {
            throw .invalidRecord
        }
        self.id = id
        self.json = try SyncRecordEnvelope.canonicalItem(json)
        self.fileNames = fileNames
        self.newestChange = newestChange
        self.needsRemoteItemForUpload = needsRemoteItemForUpload
    }
}

public struct SyncFileContent: Codable, Equatable, Sendable {
    public let length: UInt64
    public let sha256: Data

    init(length: UInt64, sha256: Data) {
        self.length = length
        self.sha256 = sha256
    }

    public init(_ descriptor: SyncFileDescriptor) {
        self.init(length: descriptor.length, sha256: descriptor.sha256)
    }
}

public struct SyncIncomingItem: Sendable {
    public let id: Data
    public let json: Data
    public let files: [String: SyncFileContent]
    public let unavailableFiles: Set<String>

    public init(id: SyncRecordID, envelope: SyncRecordEnvelope, unavailableFiles: Set<String> = []) {
        self.id = id.id
        json = envelope.item
        files = envelope.files.mapValues(SyncFileContent.init)
        self.unavailableFiles = unavailableFiles
    }
}

public struct SyncMergeResult: Sendable {
    public let items: [SyncLocalItem]
    public let retryIDs: Set<Data>

    public init(items: [SyncLocalItem], retryIDs: Set<Data> = []) {
        self.items = items
        self.retryIDs = retryIDs
    }
}

public struct SyncAcceptedWrite: Codable, Equatable, Sendable {
    public let position: UInt64
    public let envelopeDigest: Data
    public let newestChange: Date
}

public struct SyncRebaseBaseline: Sendable {
    public let agreedThrough: Date?
    public let acceptedWrite: SyncAcceptedWrite?
}

public enum SyncRotationDisposition: Sendable {
    case requireLocal, useServerCopy, omit
}

public protocol SyncCollectionAdapter: Sendable {
    var collection: RecordCollection { get }
    func localItems() async throws(SyncError) -> [SyncLocalItem]
    func localItem(id: Data) async throws(SyncError) -> SyncLocalItem?
    func rotationDisposition(for id: Data) async throws(SyncError) -> SyncRotationDisposition
    func itemForUpload(_ item: SyncLocalItem, preserving remote: SyncIncomingItem) async throws(SyncError)
        -> SyncLocalItem
    func newestChange(in item: SyncIncomingItem) async throws(SyncError) -> Date
    func merge(_ items: [SyncIncomingItem]) async throws(SyncError) -> SyncMergeResult
    func acknowledge(_ item: SyncIncomingItem, at position: UInt64) async throws(SyncError)
    func hasFile(recordID: Data, name: String, content: SyncFileContent) async throws(SyncError) -> Bool
    func receiveFile(at file: URL, recordID: Data, name: String, content: SyncFileContent) async throws(SyncError)
    func fileForUpload(named name: String, in item: SyncLocalItem) async throws(SyncError) -> URL
    func rebase(on items: [SyncIncomingItem], baselines: [Data: SyncRebaseBaseline]) async throws(SyncError)
    func releaseAfterAccountSuccession() async throws(SyncError)
    func relinquishWrites(for id: Data) async throws(SyncError)
}

public extension SyncCollectionAdapter {
    func localItem(id: Data) async throws(SyncError) -> SyncLocalItem? {
        try await localItems().first { $0.id == id }
    }

    func rotationDisposition(for id: Data) async throws(SyncError) -> SyncRotationDisposition {
        .requireLocal
    }

    func itemForUpload(_ item: SyncLocalItem, preserving remote: SyncIncomingItem) async throws(SyncError)
        -> SyncLocalItem {
        item
    }

    func releaseAfterAccountSuccession() async throws(SyncError) {}

    func relinquishWrites(for id: Data) async throws(SyncError) {}
}
