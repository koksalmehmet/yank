// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UniformTypeIdentifiers

/// Files that became clips: dropped on the menu bar icon or the panel, or moved here from the old file shelf.
/// A file clip is a Saved record of kind file, with the file copied into Yank's folder. Unless the person keeps
/// it, "Keep clips for" deletes it like any other clip.
@MainActor
final class FileClips {
    /// The server takes files up to this size, so a bigger file is not taken in.
    static let maxBytes: UInt64 = 256 * 1_024 * 1_024
    private static let dropOrigin = "shelf"
    private static let minutesToSeconds: TimeInterval = 60

    private struct LegacyShelfItem: Decodable {
        let id: UUID
        let url: URL
        let isOwned: Bool
    }

    private struct Copied: Sendable {
        let size: UInt64
        let sha256: String
        let temporary: URL
    }

    private let saved: SavedStore
    private let clips: ClipboardStore
    private let shelfDirectory: URL

    init(saved: SavedStore, clips: ClipboardStore, applicationSupport: URL) {
        self.saved = saved
        self.clips = clips
        shelfDirectory = applicationSupport.appendingPathComponent("Yank/Shelf", isDirectory: true)
    }

    /// Takes each regular file into history as a file clip. Returns whether any was taken.
    func add(_ urls: [URL]) async -> Bool {
        var added = false
        for url in ClipboardWatcher.droppableFiles(urls) {
            do {
                added = try await add(url, id: UUID(), kept: false) || added
            } catch {
                Log.store.warning("Could not take a dropped file into history.")
            }
        }
        return added
    }

    /// Moves what the old file shelf held into clips, once. A file the shelf copied stays as a kept file clip.
    /// A file it only pointed at becomes a clip with its path. The shelf folder goes to the Trash only after
    /// every copy matches its original.
    func migrateShelf() async {
        let index = shelfDirectory.appendingPathComponent("items.json")
        guard FileManager.default.fileExists(atPath: index.path) else { return }
        let items: [LegacyShelfItem]
        do {
            items = try JSONDecoder().decode([LegacyShelfItem].self, from: Data(contentsOf: index))
        } catch {
            Log.store.error("Could not read the old file shelf.")
            return
        }
        var complete = true
        for item in items {
            do {
                if item.isOwned {
                    guard FileManager.default.fileExists(atPath: item.url.path) else { continue }
                    guard try await add(item.url, id: item.id, kept: true) else {
                        complete = false
                        continue
                    }
                } else if !clips.add(ClipboardItem.text(item.url.path)) {
                    complete = false
                }
            } catch {
                Log.store.error("Could not move a shelf file into a clip.")
                complete = false
            }
        }
        guard complete else { return }
        do {
            try FileManager.default.trashItem(at: shelfDirectory, resultingItemURL: nil)
        } catch {
            Log.store.error("Could not move the old file shelf to the Trash.")
        }
    }

    /// Deletes the file clips that are older than the "Keep clips for" window. Forever keeps them all.
    func removeExpired(keepingMinutes: Int, now: Date = Date()) {
        guard keepingMinutes > 0 else { return }
        let cutoff = now.addingTimeInterval(-TimeInterval(keepingMinutes) * Self.minutesToSeconds)
        for record in saved.records where record.kind == .file && !record.isKept && record.createdAt < cutoff {
            do {
                _ = try saved.delete(id: record.id)
            } catch {
                Log.store.warning("Could not delete an old file clip.")
            }
        }
    }

    /// Returns `false` when the file was skipped: it is not a regular file, or it is too big. An id that is
    /// already a record is left alone, so a move that was cut short can run again.
    private func add(_ url: URL, id: UUID, kept: Bool) async throws -> Bool {
        if saved.record(id: id) != nil { return true }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard values.isRegularFile == true, let size = values.fileSize, UInt64(size) <= Self.maxBytes else {
            return false
        }
        let copy = try await Task.detached(priority: .utility) { try Self.copy(url) }.value
        do {
            try saved.receiveSavedFile(at: copy.temporary, id: id, name: .content)
        } catch {
            Self.discard(copy.temporary)
            throw error
        }
        let type = values.contentType?.preferredMIMEType ?? "application/octet-stream"
        let record = SavedRecord.file(
            id: id, fileName: url.lastPathComponent, mimeType: type, size: copy.size, sha256: copy.sha256,
            origin: Self.dropOrigin, kept: kept, now: Date(), deviceOrigin: nil, deviceName: ThisMac.name
        )
        try saved.save(record)
        return true
    }

    /// Copies the file to a temporary place and reads its size and SHA-256 from the copy.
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
