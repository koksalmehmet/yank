// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation
import os

struct ClipSourceFile: Sendable {
    private static let directoryMode = 0o700
    private static let fileMode = 0o600
    #if os(iOS)
    private static let protection: FileProtectionType = .completeUntilFirstUserAuthentication
    #else
    private static let protection: FileProtectionType = .complete
    #endif
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "store")

    let directory: URL
    private var file: URL { directory.appendingPathComponent("sources.json") }

    func load() -> ClipSourceStore {
        do { return try loadDurably() }
        catch {
            Self.log.error("Could not read clip sources.")
            return ClipSourceStore()
        }
    }

    func loadDurably() throws -> ClipSourceStore {
        do {
            let data = try Data(contentsOf: file)
            try prepareDirectory()
            try PrivateFileAttributes.apply(to: file, permissions: Self.fileMode, protection: Self.protection)
            return try JSONDecoder().decode(ClipSourceStore.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ClipSourceStore()
        }
    }

    func save(_ store: ClipSourceStore) {
        do { try saveDurably(store) }
        catch { Self.log.error("Could not save or remove clip sources.") }
    }

    func saveDurably(_ store: ClipSourceStore) throws {
        if store.isEmpty {
            try remove(directory)
            return
        }
        try prepareDirectory()
        let staged = directory.appendingPathComponent(".\(UUID().uuidString)")
        do {
            try JSONEncoder().encode(store).write(to: staged, options: .withoutOverwriting)
            try PrivateFileAttributes.apply(to: staged, permissions: Self.fileMode, protection: Self.protection)
            guard rename(staged.path, file.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            do { try remove(staged) }
            catch { Self.log.warning("Could not remove a clip source staging file.") }
            throw error
        }
    }

    private func remove(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.directoryMode]
        )
        try PrivateFileAttributes.apply(to: directory, permissions: Self.directoryMode, protection: Self.protection)
        var privateDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(attributes)
    }
}
