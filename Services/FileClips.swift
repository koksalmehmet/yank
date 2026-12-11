// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UniformTypeIdentifiers

/// Files that became clips: dropped on the menu bar icon or the panel, or moved here from the old file shelf.
/// A file clip is a Saved record of kind file, with the file copied into Yank's folder. Unless the person keeps
/// it, "Keep clips for" deletes it like any other clip.
@MainActor
final class FileClips {
    struct DropResult {
        var added = false
        var failed = false
    }

    private static let dropOrigin = "shelf"
    private static let minutesToSeconds: TimeInterval = 60
    private static let sweepInterval: Duration = .seconds(60)

    private struct LegacyShelfItem: Decodable {
        let id: UUID
        let url: URL
        let isOwned: Bool
    }

    private let library: SavedLibrary
    private let clips: ClipboardStore
    private let shelfDirectory: URL
    private var sweep: Task<Void, Never>?

    init(library: SavedLibrary, clips: ClipboardStore, applicationSupport: URL) {
        self.library = library
        self.clips = clips
        shelfDirectory = applicationSupport.appendingPathComponent("Yank/Shelf", isDirectory: true)
    }

    func add(_ urls: [URL]) async -> DropResult {
        let files = ClipboardWatcher.droppableFiles(urls)
        var result = DropResult(failed: files.count != urls.count)
        for url in files {
            do {
                if try await library.takeFile(url, kept: false, origin: Self.dropOrigin) != nil {
                    result.added = true
                } else {
                    result.failed = true
                }
            } catch {
                result.failed = true
                Log.store.warning("Could not take a dropped file into history.")
            }
        }
        return result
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
                if FileManager.default.fileExists(atPath: item.url.path), item.url.isFileURL {
                    guard try await library.takeFile(item.url, id: item.id, kept: item.isOwned, origin: Self.dropOrigin) != nil else {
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

    /// Deletes the expired file clips now and then once a minute, reading "Keep clips for" each time, so a change
    /// to it applies at once and a long-running Yank keeps expiring. Nothing expires while history waits for the
    /// synced settings, as for the other clips.
    func startExpiring(keepingMinutes: @escaping @MainActor () -> Int) {
        sweep?.cancel()
        sweep = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !clips.isRetentionHeldForSettings { removeExpired(keepingMinutes: keepingMinutes()) }
                do { try await Task.sleep(for: Self.sweepInterval) } catch { return }
            }
        }
    }

    func stopExpiring() {
        sweep?.cancel()
        sweep = nil
    }

    /// Deletes the file clips that are older than the "Keep clips for" window. Forever keeps them all. A file dropped on
    /// the file shelf is exempt on every device.
    private func removeExpired(keepingMinutes: Int, now: Date = Date()) {
        guard keepingMinutes > 0 else { return }
        let cutoff = now.addingTimeInterval(-TimeInterval(keepingMinutes) * Self.minutesToSeconds)
        for record in library.store.records where record.kind == .file && !record.isKept && record.origin != Self.dropOrigin
            && record.createdAt < cutoff {
            do {
                _ = try library.store.delete(id: record.id)
            } catch {
                Log.store.warning("Could not delete an old file clip.")
            }
        }
    }
}
