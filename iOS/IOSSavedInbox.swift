// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// What the share sheet hands to the app for Saved: a web address to fetch, a file to keep, or text to keep as a note. The extension
/// writes here and the app imports it the next time it opens, so the extension never touches the Saved records.
struct IOSSavedInbox: Sendable {
    enum Error: Swift.Error, Equatable {
        case full
        case fileTooLarge
        case invalidAddress
        case emptyNote
        case noteTooLarge
    }

    struct Entry: Codable, Equatable, Sendable, Identifiable {
        enum Kind: String, Codable, Sendable { case page, file, note }

        let id: UUID
        let createdAt: Date
        let kind: Kind
        /// The address of a page.
        let address: String?
        let fileName: String?
        let mimeType: String?
    }

    static let maxEntries = 50
    static let maxFileBytes: UInt64 = 256 * 1_024 * 1_024
    private static let entrySuffix = ".json"
    private static let payloadSuffix = ".payload"

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func enqueue(page address: String) throws -> Entry {
        guard address.unicodeScalars.count <= 2_048, URL(string: address)?.host != nil else { throw Error.invalidAddress }
        let entry = Entry(id: UUID(), createdAt: Date(), kind: .page, address: address, fileName: nil, mimeType: nil)
        try write(entry)
        return entry
    }

    /// Queues text to become a note. The text waits in a file next to the entry.
    func enqueue(note text: String) throws -> Entry {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Error.emptyNote }
        let data = Data(text.utf8)
        guard data.count <= SyncBlobKind.text.maximumBytes else { throw Error.noteTooLarge }
        let entry = Entry(id: UUID(), createdAt: Date(), kind: .note, address: nil, fileName: nil, mimeType: nil)
        try checkRoom()
        let payload = payloadURL(for: entry)
        do {
            try data.write(to: payload, options: .atomic)
            try write(entry)
        } catch {
            try? FileManager.default.removeItem(at: payload)
            throw error
        }
        return entry
    }

    /// Queues a file. `fill` writes its bytes to the URL it is given.
    func enqueue(fileName: String, mimeType: String, fill: (URL) throws -> Void) throws -> Entry {
        let entry = Entry(id: UUID(), createdAt: Date(), kind: .file, address: nil,
                          fileName: fileName, mimeType: mimeType)
        try checkRoom()
        let payload = payloadURL(for: entry)
        do {
            try fill(payload)
            let size = try FileManager.default.attributesOfItem(atPath: payload.path)[.size] as? UInt64 ?? 0
            guard size <= Self.maxFileBytes else { throw Error.fileTooLarge }
            try write(entry)
        } catch {
            try? FileManager.default.removeItem(at: payload)
            throw error
        }
        return entry
    }

    func pending() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(Self.entrySuffix) }
            .compactMap { name in
                try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: directory.appendingPathComponent(name)))
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func payloadURL(for entry: Entry) -> URL {
        directory.appendingPathComponent(entry.id.uuidString + Self.payloadSuffix)
    }

    /// Takes an entry, and its file, out of the inbox. Returns false when it was already gone.
    @discardableResult
    func remove(_ entry: Entry) throws -> Bool {
        let file = entryURL(for: entry)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        try FileManager.default.removeItem(at: file)
        let payload = payloadURL(for: entry)
        if FileManager.default.fileExists(atPath: payload.path) { try FileManager.default.removeItem(at: payload) }
        return true
    }

    private func entryURL(for entry: Entry) -> URL {
        directory.appendingPathComponent(entry.id.uuidString + Self.entrySuffix)
    }

    /// Makes the folder if needed, and fails when the inbox already holds as many entries as it may.
    private func checkRoom() throws {
        try prepare()
        guard try pending().count < Self.maxEntries else { throw Error.full }
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var excluded = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try excluded.setResourceValues(attributes)
    }

    private func write(_ entry: Entry) throws {
        try checkRoom()
        let file = entryURL(for: entry)
        try JSONEncoder().encode(entry).write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: file.path
        )
    }
}

extension AppGroupContainer {
    /// Where the share sheet leaves pages and files for Saved until the app imports them.
    var savedInbox: IOSSavedInbox {
        IOSSavedInbox(directory: savedDirectory.appendingPathComponent("Inbox", isDirectory: true))
    }
}
