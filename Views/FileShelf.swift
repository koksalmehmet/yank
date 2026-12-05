// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

struct FileShelfItem: Codable, Identifiable, Sendable {
    let id: UUID
    let url: URL
    let isOwned: Bool

    init(id: UUID = UUID(), url: URL, isOwned: Bool = false) {
        self.id = id
        self.url = url
        self.isOwned = isOwned
    }

    var name: String { url.lastPathComponent }
}

struct FileShelfStorage: Sendable {
    private static let directoryMode = 0o700
    private let directory: URL

    init() throws {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        directory = support.appending(path: "Yank/Shelf", directoryHint: .isDirectory)
    }

    private var index: URL { directory.appending(path: "items.json") }

    func load() throws -> [FileShelfItem] {
        do {
            return try JSONDecoder().decode([FileShelfItem].self, from: Data(contentsOf: index))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func save(_ items: [FileShelfItem]) throws {
        try createDirectory(directory)
        try JSONEncoder().encode(items).write(to: index, options: .atomic)
    }

    func write(_ data: Data, named name: String) throws -> FileShelfItem {
        try makeOwnedItem(named: name) { try data.write(to: $0, options: .atomic) }
    }

    func copy(_ source: URL) throws -> FileShelfItem {
        try makeOwnedItem(named: source.lastPathComponent) { try FileManager.default.copyItem(at: source, to: $0) }
    }

    func stagingDirectory() throws -> URL {
        let staging = directory.appending(path: "Incoming", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try createDirectory(staging)
        return staging
    }

    func cleanUp(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            Log.app.warning("Could not remove a shelf file.")
        }
    }

    func removeOwned(_ items: [FileShelfItem]) {
        for item in items where item.isOwned {
            cleanUp(ownedDirectory(for: item.id))
        }
    }

    private func makeOwnedItem(named name: String, write: (URL) throws -> Void) throws -> FileShelfItem {
        let id = UUID()
        let folder = ownedDirectory(for: id)
        try createDirectory(folder)
        let url = folder.appending(component: name)
        do {
            try write(url)
            return FileShelfItem(id: id, url: url, isOwned: true)
        } catch {
            cleanUp(folder)
            throw error
        }
    }

    private func ownedDirectory(for id: UUID) -> URL {
        directory.appending(path: "Files", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.directoryMode]
        )
    }
}

@MainActor
@Observable
final class FileShelf {
    private var savedItems: [FileShelfItem] = []
    private var pendingRemoval = Set<UUID>()
    private var removalTask: Task<Void, Never>?
    var items: [FileShelfItem] { savedItems.filter { !pendingRemoval.contains($0.id) } }
    private(set) var newestDropID: UUID?
    @ObservationIgnored private var pendingDropAnimations: Set<UUID> = []
    let storage: FileShelfStorage?

    init() {
        do {
            let storage = try FileShelfStorage()
            savedItems = try storage.load()
            self.storage = storage
        } catch {
            storage = nil
            Log.app.error("Could not read the shelf.")
        }
    }

    @discardableResult
    func insert(_ additions: [FileShelfItem]) -> Bool {
        guard !additions.isEmpty else { return false }
        let droppedURLs = Set(additions.map { $0.url.standardizedFileURL })
        let restoredIDs = savedItems.filter { droppedURLs.contains($0.url.standardizedFileURL) }.map(\.id)
        var urls = Set(savedItems.map { $0.url.standardizedFileURL })
        let unique = additions.filter { urls.insert($0.url.standardizedFileURL).inserted }
        guard unique.isEmpty || save(unique + savedItems) else {
            storage?.removeOwned(unique)
            return false
        }
        pendingRemoval.subtract(restoredIDs)
        if pendingRemoval.isEmpty {
            removalTask?.cancel()
            removalTask = nil
        }
        pendingDropAnimations.formUnion(unique.map(\.id))
        newestDropID = unique.first?.id
        return true
    }

    func reload() {
        guard let storage else { return }
        do {
            savedItems = try storage.load()
        } catch {
            Log.app.error("Could not read the shelf.")
        }
    }

    func takeDropAnimation(for id: UUID) -> Bool {
        pendingDropAnimations.remove(id) != nil
    }

    func remove(_ id: UUID? = nil, onFailure: @escaping @MainActor () -> Void) -> Int {
        let removed = items.filter { id == nil || $0.id == id }
        guard !removed.isEmpty else { return 0 }
        let ids = removed.map(\.id)
        pendingDropAnimations.subtract(ids)
        pendingRemoval.formUnion(ids)
        removalTask?.cancel()
        removalTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds))
            } catch is CancellationError {
                return
            } catch {
                Log.app.error("Could not wait to remove shelf items.")
            }
            guard let self else { return }
            self.writePendingRemovals(onFailure: onFailure)
            self.removalTask = nil
        }
        return pendingRemoval.count
    }

    func commitPendingRemovals() {
        removalTask?.cancel()
        removalTask = nil
        writePendingRemovals(onFailure: {})
    }

    private func writePendingRemovals(onFailure: @escaping @MainActor () -> Void) {
        guard !pendingRemoval.isEmpty else { return }
        let removed = savedItems.filter { pendingRemoval.contains($0.id) }
        let saved = save(items)
        pendingRemoval.removeAll()
        if saved { storage?.removeOwned(removed) }
        else { onFailure() }
    }

    func undoRemoval() -> Bool {
        guard !pendingRemoval.isEmpty else { return false }
        removalTask?.cancel()
        removalTask = nil
        pendingRemoval.removeAll()
        return true
    }

    private func save(_ items: [FileShelfItem]) -> Bool {
        guard let storage else { return false }
        do {
            try storage.save(items)
            savedItems = items
            return true
        } catch {
            Log.app.error("Could not save the shelf.")
            return false
        }
    }
}
