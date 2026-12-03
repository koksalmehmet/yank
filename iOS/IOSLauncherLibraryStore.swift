// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation

@MainActor
@Observable
final class IOSLauncherLibraryStore: LauncherLibrarySyncStore {
    private let container: AppGroupContainer?
    @ObservationIgnored private let io = DispatchQueue(label: "com.thepatientzero.yank.ios.library", qos: .utility)
    private(set) var libraryForSync: LauncherLibrary
    private(set) var isReady: Bool

    init(container: AppGroupContainer?) {
        self.container = container
        libraryForSync = LauncherLibrary()
        isReady = false
    }

    #if DEBUG
    init(fixture: LauncherLibrary) {
        container = nil
        libraryForSync = fixture
        isReady = true
    }
    #endif

    func loadIfNeeded() throws {
        guard !isReady else { return }
        guard let container else { throw CocoaError(.fileReadNoPermission) }
        libraryForSync = try io.sync { try Self.load(container) }
        isReady = true
    }

    private nonisolated static func load(_ container: AppGroupContainer) throws -> LauncherLibrary {
        let file = LauncherLibraryFile(directory: container.launcherLibraryDirectory)
        if let saved = try file.loadIfPresent() { return saved }
        let sync = container.url.appendingPathComponent("ServerSync", isDirectory: true)
        let account = sync.appendingPathComponent("Account/Library", isDirectory: true)
        let leaving = sync.appendingPathComponent("Leaving/Library", isDirectory: true)
        let migrated = try IOSLauncherLibraryReader.load(from: account)
            ?? IOSLauncherLibraryReader.load(from: leaving) ?? LauncherLibrary()
        try file.save(migrated)
        return migrated
    }

    func replaceLibraryForSync(_ library: LauncherLibrary) throws {
        try loadIfNeeded()
        guard library != libraryForSync else { return }
        if let container {
            try io.sync {
                try LauncherLibraryFile(directory: container.launcherLibraryDirectory).save(library)
            }
        }
        libraryForSync = library
        NotificationCenter.default.post(name: .yankLauncherLibraryChanged, object: self)
    }

    func prepareLibraryForCloudSync() async throws {
        guard !isReady else { return }
        guard let container else { throw CocoaError(.fileReadNoPermission) }
        let loaded: LauncherLibrary = try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result { try Self.load(container) }) }
        }
        try Task.checkCancellation()
        guard !isReady else { return }
        libraryForSync = loaded
        isReady = true
    }

    func replaceLibraryFromCloudSync(_ library: LauncherLibrary) async throws {
        try Task.checkCancellation()
        let previous = libraryForSync
        guard library != previous else { return }
        libraryForSync = library
        guard let directory = container?.launcherLibraryDirectory else { return }
        do {
            try await withCheckedThrowingContinuation { continuation in
                io.async {
                    continuation.resume(with: Result { try LauncherLibraryFile(directory: directory).save(library) })
                }
            }
        } catch {
            if libraryForSync == library { libraryForSync = previous }
            throw error
        }
    }
}
