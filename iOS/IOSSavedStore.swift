// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import Observation

/// Notes, pages, meetings and files kept in the App Group, and the files they carry. The sync reads and replaces
/// the records whole through `SavedSyncStore`; the screens change them one at a time.
@MainActor
@Observable
final class IOSSavedStore: SavedSyncStore {
    private struct StoredRecord: Codable {
        let id: UUID
        let kind: String
        let createdAt: Date
        let fields: [String: LauncherField<ItemJSON>]
        let attributes: [String: ItemJSON]

        init(_ record: SavedRecord) {
            id = record.id
            kind = record.kindName
            createdAt = record.createdAt
            fields = record.fields
            attributes = record.attributes
        }

        var record: SavedRecord {
            SavedRecord(id: id, kindName: kind, createdAt: createdAt, fields: fields, attributes: attributes)
        }
    }

    private struct StoredFile: Codable {
        let records: [StoredRecord]
    }

    private static let recordsFilename = "records.json"
    private static let filesDirectoryName = "Files"
    private nonisolated static let hashChunkBytes = 1 << 20
    private static let directoryMode = 0o700
    private static let fileMode = 0o600

    private let directory: URL?
    private(set) var savedForSync: [SavedRecord] = []
    private(set) var isReady = false

    init(container: AppGroupContainer?) {
        directory = container?.savedDirectory
    }

    /// Whether the App Group is there to keep Saved items in.
    var isAvailable: Bool { directory != nil }

    /// What the screens list: items of a kind this build knows, not deleted, newest change first.
    var records: [SavedRecord] {
        savedForSync.filter { !$0.isDeleted && $0.kind != nil }
            .sorted { $0.newestChange > $1.newestChange }
    }

    /// The current time to the millisecond, the precision the change times of a record keep.
    nonisolated static func now() -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1_000).rounded() / 1_000)
    }

    func record(id: UUID) -> SavedRecord? {
        savedForSync.first { $0.id == id && !$0.isDeleted }
    }

    // MARK: Loading and saving

    func loadIfNeeded() throws {
        guard !isReady else { return }
        guard let directory else { throw CocoaError(.fileReadNoPermission) }
        let file = directory.appendingPathComponent(Self.recordsFilename)
        if FileManager.default.fileExists(atPath: file.path) {
            let stored = try JSONDecoder().decode(StoredFile.self, from: Data(contentsOf: file))
            savedForSync = stored.records.map(\.record)
        }
        isReady = true
        pruneDeletedFiles()
    }

    func replaceSavedForSync(_ records: [SavedRecord]) throws {
        try loadIfNeeded()
        guard records != savedForSync else { return }
        try write(records)
        savedForSync = records
    }

    private func write(_ records: [SavedRecord]) throws {
        guard let directory else { throw CocoaError(.fileWriteNoPermission) }
        try prepare(directory)
        let data = try JSONEncoder().encode(StoredFile(records: records.map(StoredRecord.init)))
        let file = directory.appendingPathComponent(Self.recordsFilename)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: Self.fileMode, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: file.path
        )
    }

    private func prepare(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.directoryMode]
        )
        var excluded = url
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try excluded.setResourceValues(attributes)
    }

    // MARK: Changes from the screens

    /// Adds a record, or replaces the one with the same id.
    func save(_ record: SavedRecord) throws {
        try loadIfNeeded()
        var next = savedForSync
        if let index = next.firstIndex(where: { $0.id == record.id }) {
            next[index] = record
        } else {
            next.append(record)
        }
        try write(next)
        savedForSync = next
        NotificationCenter.default.post(name: .yankSavedChanged, object: self)
    }

    /// Changes one record in place. Does nothing when the record is gone.
    func update(id: UUID, _ change: (inout SavedRecord, Date) -> Void) throws {
        try loadIfNeeded()
        guard var current = record(id: id) else { return }
        change(&current, Self.now())
        try save(current)
    }

    /// Deletes a record and returns what it was, for Undo.
    func delete(id: UUID) throws -> SavedRecord? {
        guard let original = record(id: id) else { return nil }
        var removed = original
        removed.delete(now: Self.now())
        try save(removed)
        return original
    }

    func restore(_ original: SavedRecord) throws {
        guard var current = savedForSync.first(where: { $0.id == original.id }) else { return }
        current.restore(original, now: Self.now())
        try save(current)
    }

    // MARK: Files

    private func fileDirectory(id: UUID) -> URL? {
        directory?.appendingPathComponent(Self.filesDirectoryName, isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func fileURL(id: UUID, name: SavedRecord.FileName) -> URL? {
        fileDirectory(id: id)?.appendingPathComponent(name.rawValue)
    }

    func hasFile(id: UUID, name: SavedRecord.FileName) -> Bool {
        fileURL(id: id, name: name).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func readFile(id: UUID, name: SavedRecord.FileName) -> Data? {
        guard let url = fileURL(id: id, name: name) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Keeps `data` as the record's file. The record names the file once it is saved with its `hasText` or
    /// `hasTranscript` field set.
    func writeFile(_ data: Data, id: UUID, name: SavedRecord.FileName) throws {
        guard let url = fileURL(id: id, name: name), let folder = fileDirectory(id: id) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try prepare(folder)
        try data.write(to: url, options: .atomic)
        try protect(url)
    }

    /// Keeps a file as a Saved file and takes the file at `url` over. The same bytes saved twice stay one
    /// record, and the earlier one is returned.
    func addFile(at url: URL, fileName: String, mimeType: String, origin: String) async throws -> SavedRecord {
        try loadIfNeeded()
        let digest = try await Task.detached { try IOSSavedStore.hexDigest(of: url) }.value
        if let existing = savedForSync.first(where: { !$0.isDeleted && $0.kind == .file && $0.sha256 == digest }) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                clipStoreLog.error("Could not remove a file that was already saved.")
            }
            return existing
        }
        guard let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 else {
            throw CocoaError(.fileReadUnknown)
        }
        let record = SavedRecord.file(
            fileName: fileName, mimeType: mimeType, size: size, sha256: digest, origin: origin, kept: true,
            now: Self.now(), deviceOrigin: DeviceIdentity.current, deviceName: IOSDeviceWords.name
        )
        try receiveSavedFile(at: url, id: record.id, name: .content)
        do {
            try save(record)
        } catch {
            if let kept = fileURL(id: record.id, name: .content) {
                do { try FileManager.default.removeItem(at: kept) } catch {
                    clipStoreLog.error("Could not remove a file that was not saved.")
                }
            }
            throw error
        }
        return record
    }

    /// Moves a file the person picked or the sync downloaded into place, replacing an earlier copy.
    func receiveSavedFile(at file: URL, id: UUID, name: SavedRecord.FileName) throws {
        guard let url = fileURL(id: id, name: name), let folder = fileDirectory(id: id) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try prepare(folder)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.moveItem(at: file, to: url)
        try protect(url)
    }

    func hasSavedFile(id: UUID, name: SavedRecord.FileName, length: UInt64, sha256: Data) async -> Bool {
        guard let url = fileURL(id: id, name: name),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
              size == length else { return false }
        return (try? await Task.detached { try Self.digest(of: url) }.value) == sha256
    }

    func savedFileForUpload(id: UUID, name: SavedRecord.FileName) throws -> URL {
        guard let url = fileURL(id: id, name: name), FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    /// SHA-256 of the file as 64 lowercase hex digits, read a megabyte at a time.
    nonisolated static func hexDigest(of url: URL) throws -> String {
        try digest(of: url).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func digest(of url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: hashChunkBytes), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    /// Removes the files of records that are deleted, since a deleted record names no files. Undo needs them
    /// until the undo window passes, so this runs at launch and when that window ends.
    func pruneDeletedFiles() {
        guard isReady, let root = directory?.appendingPathComponent(Self.filesDirectoryName, isDirectory: true),
              let folders = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        // A file can arrive before its record, so only the files of records known to be deleted go.
        let deletedRecords = savedForSync.filter(\.isDeleted)
        for record in deletedRecords where record.kind == .meeting {
            IOSMeetingAudio.delete(record.id)
        }
        let deleted = Set(deletedRecords.map(\.id.uuidString))
        for folder in folders where deleted.contains(folder) {
            do {
                try FileManager.default.removeItem(at: root.appendingPathComponent(folder, isDirectory: true))
            } catch {
                clipStoreLog.error("Could not remove the files of a deleted Saved item.")
            }
        }
    }

    private func protect(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: Self.fileMode, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }
}
