// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CoreServices
import Foundation
import UniformTypeIdentifiers

/// What the person keeps in Saved: notes, pages, files and meetings. Every way of saving goes through here, so a
/// link saved twice is one page and a file saved twice is one file.
@MainActor
final class SavedLibrary {
    enum Failure: Error {
        case nothingToSave, notAWebAddress, unreadableFile
    }

    /// The server takes files up to this size, so a bigger file is not taken in.
    static let maxFileBytes: UInt64 = 256 * 1_024 * 1_024

    /// The only file types Yank opens: pictures, documents without macros, sound and video, as on Windows and Linux.
    /// Any other type, which includes every type that can start a program or run a script when opened, is shown in
    /// Finder.
    private static let openableExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "tif", "tiff", "pdf", "txt", "md", "csv", "docx", "xlsx",
        "pptx", "mp3", "m4a", "wav", "flac", "ogg", "mp4", "mov", "mkv", "webm"
    ]

    /// What saving did: the item that now holds it, and whether it was added or already there.
    struct Result {
        let record: SavedRecord
        let isNew: Bool
    }

    private struct Copied: Sendable {
        let size: UInt64
        let sha256: String
        let temporary: URL
    }

    let store: SavedStore

    init(store: SavedStore) {
        self.store = store
    }

    // MARK: Saving

    /// A note, as it was typed. Text that is already a note is that note.
    @discardableResult
    func saveNote(_ text: String, group: String? = nil) throws -> Result {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(utf8Bytes: SavedRecord.maxNoteBytes)
        guard !trimmed.isEmpty else { throw Failure.nothingToSave }
        if let existing = store.records.first(where: { $0.kind == .note && $0.text == trimmed }) {
            return Result(record: existing, isNew: false)
        }
        let note = SavedRecord.note(text: String(trimmed.prefix(maxNoteCharacters(for: trimmed))), group: group,
                                    now: Date(), deviceName: ThisMac.name)
        try store.save(note)
        return Result(record: note, isNew: true)
    }

    func saveText(_ text: String) async throws -> Result {
        if let address = SavedRecord.normalizedWebAddress(text) { return try await savePage(address) }
        return try saveNote(text)
    }

    func saveImage(_ data: Data) async throws -> Result {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { Self.discard(folder) }
        let file = folder.appendingPathComponent("Image.png")
        try data.write(to: file)
        guard let result = try await takeFile(file, kept: true, origin: "save") else { throw Failure.unreadableFile }
        return result
    }

    /// A page by its address. The page is fetched here, because only the device that saves it can read it.
    @discardableResult
    func savePage(_ address: String) async throws -> Result {
        guard let trimmed = SavedRecord.normalizedWebAddress(address) else { throw Failure.notAWebAddress }
        if let existing = store.records.first(where: { $0.kind == .page && $0.address.flatMap(SavedRecord.normalizedWebAddress) == trimmed }) {
            return Result(record: existing, isNew: false)
        }
        let page: PageText.Page
        do {
            page = try await PageText.fetch(trimmed)
        } catch PageText.Failure.notAWebAddress {
            throw Failure.notAWebAddress
        } catch {
            // A page that cannot be read now is still worth keeping by its address.
            Log.store.info("Saved a page without its text because it could not be read.")
            page = PageText.Page(title: "", text: "")
        }
        let record = SavedRecord.page(address: trimmed, title: page.title, hasText: !page.text.isEmpty, now: Date(),
                                      deviceName: ThisMac.name)
        if !page.text.isEmpty { try store.writeFile(Data(page.text.utf8), id: record.id, name: .text) }
        try store.save(record)
        return Result(record: record, isNew: true)
    }

    /// A file on this Mac, as a Saved file or as a file clip. A file with the same contents is the same file.
    @discardableResult
    func takeFile(_ url: URL, id: UUID = UUID(), kept: Bool, origin: String) async throws -> Result? {
        if let existing = store.record(id: id) { return Result(record: existing, isNew: false) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard values.isRegularFile == true, let size = values.fileSize, UInt64(size) <= Self.maxFileBytes else {
            return nil
        }
        let copy = try await Task.detached(priority: .utility) { try Self.copy(url) }.value
        if Task.isCancelled {
            Self.discard(copy.temporary)
            throw CancellationError()
        }
        if let same = store.records.first(where: { $0.kind == .file && $0.sha256 == copy.sha256 }) {
            Self.discard(copy.temporary)
            if kept, !same.isKept { try store.update(id: same.id) { record, now in record.set(.kept, .boolean(true), now: now) } }
            return store.record(id: same.id).map { Result(record: $0, isNew: false) }
        }
        do {
            try store.receiveSavedFile(at: copy.temporary, id: id, name: .content)
        } catch {
            Self.discard(copy.temporary)
            throw error
        }
        let record = SavedRecord.file(
            id: id, fileName: url.lastPathComponent,
            mimeType: values.contentType?.preferredMIMEType ?? "application/octet-stream", size: copy.size,
            sha256: copy.sha256, origin: origin, kept: kept, now: Date(), deviceOrigin: nil, deviceName: ThisMac.name
        )
        try store.save(record)
        return Result(record: record, isNew: true)
    }

    // MARK: Reading

    func pageText(of record: SavedRecord) -> String? {
        store.readFile(id: record.id, name: .text).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A copy of a Saved file under its own name, in a temporary folder, so another app can open it.
    func openableCopy(of record: SavedRecord) throws -> URL {
        let fileName = record.kind == .voice ? record.voiceFileName : record.fileName
        guard let name = fileName, store.hasFile(id: record.id, name: .content) else {
            throw Failure.unreadableFile
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yank-open-\(record.id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = folder.appendingPathComponent(Self.safeFileName(name))
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.copyItem(at: store.fileURL(id: record.id, name: .content), to: target)
        var marked = URLResourceValues()
        marked.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var quarantined = target
        try quarantined.setResourceValues(marked)
        return target
    }

    /// Whether Yank may open this file itself. Any other file is only shown in Finder.
    static func opensDirectly(_ file: URL) -> Bool {
        openableExtensions.contains(file.pathExtension.lowercased())
    }

    /// A file name that stays in its folder: the last part of the synced name, without leading dots.
    private static func safeFileName(_ name: String) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? ""
        let trimmed = last.drop { $0 == "." }
        return trimmed.isEmpty ? "File" : String(trimmed)
    }

    /// The names of the groups in use, for choosing where an item goes.
    var groups: [String] {
        Array(Set(store.records.compactMap(\.group))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func maxNoteCharacters(for text: String) -> Int {
        var count = text.count
        while String(text.prefix(count)).utf8.count > SavedRecord.maxNoteBytes { count -= 1 }
        return count
    }

    // MARK: Copying

    /// Copies the file to a temporary place and reads its size and SHA-256 from the copy, which must match the
    /// original.
    private nonisolated static func copy(_ source: URL) throws -> Copied {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("yank-file-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: temporary)
        do {
            let hash = try SavedStore.hexDigest(of: temporary)
            let size = try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? UInt64 ?? 0
            let original = try SavedStore.hexDigest(of: source)
            guard hash == original else { throw CocoaError(.fileReadCorruptFile) }
            return Copied(size: size, sha256: hash, temporary: temporary)
        } catch {
            discard(temporary)
            throw error
        }
    }

    private nonisolated static func discard(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            Log.store.warning("Could not remove a temporary file copy.")
        }
    }
}
