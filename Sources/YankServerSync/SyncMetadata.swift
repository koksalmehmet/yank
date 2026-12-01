// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(Darwin)
import Darwin
import os
#endif
import Foundation
#if SWIFT_PACKAGE
import YankSync
#endif

@MainActor
final class SyncMetadata {
    struct Entry: Codable, Equatable {
        var settled: [String: FieldVersion] = [:]
        var unanswered: [String: FieldVersion] = [:]
        var extras: ItemObject = [:]
        var keptAt: ItemTime?
        var deletion: ItemTime?

        mutating func settle(_ fields: [String: FieldVersion]) {
            settled.merge(fields) { old, new in new.time >= old.time ? new : old }
            for (key, field) in fields where unanswered[key].map({ $0.time <= field.time }) == true {
                unanswered.removeValue(forKey: key)
            }
        }

        mutating func receive(_ fields: [String: FieldVersion], local: [String: FieldVersion]) {
            var remote: [String: FieldVersion] = [:]
            for (key, field) in fields {
                if local[key] == field, settled[key].map({ $0.time < field.time }) ?? true {
                    unanswered[key] = field
                } else {
                    remote[key] = field
                }
            }
            settle(remote)
        }

        func localChanges(_ fields: [String: FieldVersion], baseline: SyncRebaseBaseline?) -> Set<String> {
            Set(fields.compactMap { key, value in
                if unanswered[key] == value { return key }
                if let receipt = settled[key] {
                    guard value.time > receipt.time,
                          key != "capture" || value.fingerprint != receipt.fingerprint else { return nil }
                    return key
                }
                if let cutoff = baseline?.acceptedWrite?.newestChange ?? baseline?.agreedThrough,
                   value.time.date <= cutoff { return nil }
                return key
            })
        }
    }

    private let file: URL
    private(set) var entries: [Data: Entry]

    init(directory: URL, collection: RecordCollection) throws(SyncError) {
        file = directory.appendingPathComponent(collection.rawValue + ".json")
        do {
            entries = try JSONDecoder().decode([Data: Entry].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            entries = [:]
        } catch { throw .inputOutput }
    }

    func save(_ next: [Data: Entry]) throws(SyncError) {
        guard next != entries else { return }
        do {
            try ServerSyncDisk.write(try encodeItem(next), to: file)
            entries = next
        } catch { throw .inputOutput }
    }
}

enum ServerSyncDisk {
    static func write(_ data: Data, to file: URL) throws {
        let directory = file.deletingLastPathComponent()
        #if os(Windows)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        #else
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var privateDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(attributes)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        defer {
            if FileManager.default.fileExists(atPath: staged.path) {
                do { try FileManager.default.removeItem(at: staged) }
                catch { log.error("Could not remove a server sync staging file.") }
            }
        }
        try data.write(to: staged, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try atomicRename(staged, file)
        #endif
    }

    #if canImport(Darwin)
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "serverSync")

    private static func atomicRename(_ staged: URL, _ file: URL) throws {
        guard rename(staged.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    #endif
}
