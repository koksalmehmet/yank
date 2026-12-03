// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(Darwin)
import Darwin
import os
#endif

public struct LauncherLibraryFile {
    #if canImport(Darwin)
    private static let directoryMode = 0o700
    private static let fileMode = 0o600
    #if os(iOS)
    private static let protection: FileProtectionType = .completeUntilFirstUserAuthentication
    #else
    private static let protection: FileProtectionType = .complete
    #endif
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "app")

    #endif

    let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }
    private var file: URL { directory.appendingPathComponent("library.json") }

    public func load() throws -> LauncherLibrary {
        try loadIfPresent() ?? LauncherLibrary()
    }

    public func loadIfPresent() throws -> LauncherLibrary? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let data = try Data(contentsOf: file)
        let library = try JSONDecoder().decode(LauncherLibrary.self, from: data)
        #if canImport(Darwin)
        try prepareDirectory()
        try PrivateFileAttributes.apply(to: file, permissions: Self.fileMode, protection: Self.protection)
        #endif
        return library
    }

    public func save(_ library: LauncherLibrary) throws {
        #if os(Windows)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(library).write(to: file, options: .atomic)
        #else
        try prepareDirectory()
        let staged = directory.appendingPathComponent(".\(UUID().uuidString)")
        do {
            try JSONEncoder().encode(library).write(to: staged, options: .withoutOverwriting)
            try PrivateFileAttributes.apply(to: staged, permissions: Self.fileMode, protection: Self.protection)
            guard rename(staged.path, file.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            do {
                try FileManager.default.removeItem(at: staged)
            } catch let cleanupError as CocoaError where cleanupError.code == .fileNoSuchFile {
                throw error
            } catch {
                Self.log.warning("Could not remove a launcher library staging file.")
            }
            throw error
        }
        #endif
    }

    #if canImport(Darwin)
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
    #endif
}
