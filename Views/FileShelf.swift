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
    private(set) var items: [FileShelfItem] = []
    private(set) var newestDropID: UUID?
    @ObservationIgnored private var pendingDropAnimations: Set<UUID> = []
    let storage: FileShelfStorage?

    init() {
        do {
            let storage = try FileShelfStorage()
            items = try storage.load()
            self.storage = storage
        } catch {
            storage = nil
            Log.app.error("Could not read the shelf.")
        }
    }

    @discardableResult
    func insert(_ additions: [FileShelfItem]) -> Bool {
        var urls = Set(items.map { $0.url.standardizedFileURL })
        let unique = additions.filter { urls.insert($0.url.standardizedFileURL).inserted }
        if unique.isEmpty { return !additions.isEmpty }
        guard save(unique + items) else {
            storage?.removeOwned(unique)
            return false
        }
        pendingDropAnimations.formUnion(unique.map(\.id))
        newestDropID = unique.first?.id
        return true
    }

    func reload() {
        guard let storage else { return }
        do {
            items = try storage.load()
        } catch {
            Log.app.error("Could not read the shelf.")
        }
    }

    func takeDropAnimation(for id: UUID) -> Bool {
        pendingDropAnimations.remove(id) != nil
    }

    @discardableResult
    func remove(_ id: UUID? = nil) -> Bool {
        let remaining = items.filter { id != nil && $0.id != id }
        guard remaining.count != items.count else { return true }
        let removed = items.filter { id == nil || $0.id == id }
        guard save(remaining) else { return false }
        pendingDropAnimations.subtract(removed.map(\.id))
        storage?.removeOwned(removed)
        return true
    }

    private func save(_ items: [FileShelfItem]) -> Bool {
        guard let storage else { return false }
        do {
            try storage.save(items)
            self.items = items
            return true
        } catch {
            Log.app.error("Could not save the shelf.")
            return false
        }
    }
}
