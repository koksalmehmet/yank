// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

#if DEBUG
#if os(macOS)
enum DebugYankWindow {
    private static let arguments = ProcessInfo.processInfo.arguments
    private static let syncFlags = ["-YankDebugSyncSetup", "-YankDebugSyncPress", "-YankDebugSyncConfirm"]

    static var place: YankSettingsPlace? {
        if DebugSyncSettings.usesFixture || syncFlags.contains(where: arguments.contains) {
            return .sync
        }
        if let name = argument(after: "-YankDebugHome") {
            if let place = YankSettingsPlace(rawValue: name) { return place }
            switch name {
            case "devices": return .sync
            case "yank": return .about
            case "access", "assistant": return .launcher
            case "tools": return .tools
            default:
                if YankTool.ID(rawValue: name) != nil { return .launcher }
            }
        }
        return arguments.contains("-YankDebugOpenSettings") || firstRun ? .general : nil
    }

    static var setting: String? { argument(after: "-YankDebugHomeSetting") }
    static var firstRun: Bool { arguments.contains("-YankDebugFirstRun") }

    private static func argument(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag),
              let argument = arguments.dropFirst(index + 1).first,
              !argument.hasPrefix("-") else { return nil }
        return argument
    }
}
#endif

extension DebugSyncSettings {
    static let usesFileVault = ProcessInfo.processInfo.arguments.contains("-YankDebugSyncFileVault")
}

private enum DebugSyncPlist {
    static func read(_ file: URL) throws(SyncError) -> [String: Data] {
        do {
            let bytes = try Data(contentsOf: file)
            return try PropertyListDecoder().decode([String: Data].self, from: bytes)
        } catch {
            let failure = error as NSError
            guard failure.domain == NSCocoaErrorDomain, failure.code == CocoaError.fileReadNoSuchFile.rawValue else {
                throw .inputOutput
            }
            return [:]
        }
    }

    static func write(_ records: [String: Data], to file: URL) throws(SyncError) {
        do {
            try SyncDisk.createDirectory(file.deletingLastPathComponent())
            try SyncDisk.write(PropertyListEncoder().encode(records), to: file)
        } catch { throw .inputOutput }
    }

    static func remove(_ file: URL) throws(SyncError) {
        do { try FileManager.default.removeItem(at: file) }
        catch {
            let failure = error as NSError
            guard failure.domain == NSCocoaErrorDomain, failure.code == CocoaError.fileNoSuchFile.rawValue else {
                throw .inputOutput
            }
        }
    }
}

private func debugAccountKey(_ id: Data) throws(SyncError) -> String {
    guard id.count == Wire.idSize else { throw .invalidLength }
    return Wire.hex(id)
}

actor DebugSyncFileVault: SyncSeedVault {
    private let file: URL

    init(directory: URL) {
        file = directory.appendingPathComponent("DebugSeeds.plist")
    }

    func store(_ seed: Data, for accountID: Data) throws(SyncError) {
        guard seed.count == Wire.seedSize else { throw .invalidLength }
        let key = try debugAccountKey(accountID)
        var seeds = try DebugSyncPlist.read(file)
        seeds[key] = seed
        try DebugSyncPlist.write(seeds, to: file)
    }

    func load(for accountID: Data) throws(SyncError) -> Data? {
        let key = try debugAccountKey(accountID)
        let seed = try DebugSyncPlist.read(file)[key]
        guard seed == nil || seed?.count == Wire.seedSize else { throw .invalidLength }
        return seed
    }

    func delete(for accountID: Data) throws(SyncError) {
        let key = try debugAccountKey(accountID)
        var seeds = try DebugSyncPlist.read(file)
        guard seeds.removeValue(forKey: key) != nil else { return }
        if seeds.isEmpty { try deleteAll() }
        else { try DebugSyncPlist.write(seeds, to: file) }
    }

    func deleteAll() throws(SyncError) {
        try DebugSyncPlist.remove(file)
    }
}

actor DebugSyncFileGrantStore: SyncGrantStore {
    private let file: URL

    init(directory: URL) {
        file = directory.appendingPathComponent("DebugGrants.plist")
    }

    func load(for accountID: Data) throws(SyncError) -> SyncGrant? {
        let key = try debugAccountKey(accountID)
        guard let bytes = try DebugSyncPlist.read(file)[key] else { return nil }
        let grant: SyncGrant
        do { grant = try JSONDecoder().decode(SyncGrant.self, from: bytes) }
        catch { throw .invalidPayload }
        guard grant.accountID == accountID else { throw .invalidPayload }
        return grant
    }

    func save(_ grant: SyncGrant) throws(SyncError) {
        let key = try debugAccountKey(grant.accountID)
        let bytes: Data
        do { bytes = try JSONEncoder().encode(grant) }
        catch { throw .inputOutput }
        var grants = try DebugSyncPlist.read(file)
        grants[key] = bytes
        try DebugSyncPlist.write(grants, to: file)
    }

    func delete(for accountID: Data) throws(SyncError) {
        let key = try debugAccountKey(accountID)
        var grants = try DebugSyncPlist.read(file)
        guard grants.removeValue(forKey: key) != nil else { return }
        if grants.isEmpty { try deleteAll() }
        else { try DebugSyncPlist.write(grants, to: file) }
    }

    func delete(forServer server: String) throws(SyncError) {
        var grants = try DebugSyncPlist.read(file)
        let removing = grants.compactMap { key, bytes -> String? in
            guard let grant = try? JSONDecoder().decode(SyncGrant.self, from: bytes) else { return nil }
            return grant.server == server || grant.server == nil ? key : nil
        }
        guard !removing.isEmpty else { return }
        for key in removing { grants.removeValue(forKey: key) }
        if grants.isEmpty { try deleteAll() }
        else { try DebugSyncPlist.write(grants, to: file) }
    }

    func deleteAll() throws(SyncError) {
        try DebugSyncPlist.remove(file)
    }
}

actor DebugSyncFileDeviceKeyStore: SyncDeviceKeyStore {
    private let file: URL

    init(directory: URL) {
        file = directory.appendingPathComponent("DebugDeviceKeys.plist")
    }

    func loadOrCreate(for address: SyncServerAddress) throws(SyncError) -> (key: any SyncDeviceKey, replaced: Bool) {
        var records = try DebugSyncPlist.read(file)
        if let stored = records[address.text] {
            switch try SyncDeviceKeyBlob.open(stored) {
            case .key(let key):
                return (key, false)
            case .unusableBlob:
                let made = try SyncDeviceKeyBlob.make()
                records[address.text] = made.bytes
                try DebugSyncPlist.write(records, to: file)
                return (made.key, true)
            }
        }
        let made = try SyncDeviceKeyBlob.make()
        records[address.text] = made.bytes
        try DebugSyncPlist.write(records, to: file)
        return (made.key, false)
    }

    func deleteAll() throws(SyncError) {
        try DebugSyncPlist.remove(file)
    }
}

#endif
