// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation

struct LauncherUsageFile {
    private static let directoryMode = 0o700
    private static let fileMode = 0o600
    private static let protection: FileProtectionType = .complete

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    init() throws {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        )
        self.init(directory: support.appendingPathComponent("Yank/Launcher", isDirectory: true))
    }

    func load() throws -> LauncherUsage {
        let usage = try load(LauncherUsage.self, named: "usage.json") ?? LauncherUsage()
        guard usage.entries.values.allSatisfy({ $0.weight.isFinite && $0.weight >= 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return usage
    }

    func save(_ usage: LauncherUsage) throws {
        try save(usage, named: "usage.json")
    }

    func loadAliases() throws -> LauncherAliases {
        let aliases = try load(LauncherAliases.self, named: "aliases.json") ?? LauncherAliases()
        guard aliases.version == LauncherAliases.currentVersion else {
            throw CocoaError(.fileReadUnknown)
        }
        return aliases
    }

    func saveAliases(_ aliases: LauncherAliases) throws {
        try save(aliases, named: "aliases.json")
    }

    func loadNote() throws -> String {
        guard let data = try loadData(named: "note.txt") else { return "" }
        guard let note = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return note
    }

    func saveNote(_ text: String) throws {
        try saveData(Data(text.utf8), named: "note.txt")
    }

    private func load<Value: Decodable>(_ type: Value.Type, named name: String) throws -> Value? {
        guard let data = try loadData(named: name) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    private func loadData(named name: String) throws -> Data? {
        let file = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try prepareDirectory()
        try PrivateFileAttributes.apply(to: file, permissions: Self.fileMode, protection: Self.protection)
        return try Data(contentsOf: file)
    }

    private func save(_ value: some Encodable, named name: String) throws {
        try saveData(JSONEncoder().encode(value), named: name)
    }

    private func saveData(_ data: Data, named name: String) throws {
        try prepareDirectory()
        let file = directory.appendingPathComponent(name)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        do {
            try data.write(to: staged, options: .withoutOverwriting)
            try PrivateFileAttributes.apply(to: staged, permissions: Self.fileMode, protection: Self.protection)
            guard rename(staged.path, file.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            do {
                try FileManager.default.removeItem(at: staged)
            } catch let cleanupError as CocoaError where cleanupError.code == .fileNoSuchFile {
                // The write did not get far enough to create a staging file.
            } catch {
                Log.app.warning("Could not remove a launcher usage staging file.")
            }
            throw error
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
