// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit) && canImport(Security)
import CryptoKit
import CryptoTokenKit
import Foundation
import Security

public struct SecureEnclaveSyncDeviceKey: SyncDeviceKey {
    private let privateKey: SecureEnclave.P256.Signing.PrivateKey
    public let x: Data
    public let y: Data

    public init() throws(SyncError) {
        let key: SecureEnclave.P256.Signing.PrivateKey
        do { key = try SecureEnclave.P256.Signing.PrivateKey() }
        catch { throw .cryptographicFailure }
        try self.init(privateKey: key)
    }

    fileprivate static func load(dataRepresentation: Data) throws(SyncError) -> SecureEnclaveSyncDeviceKey? {
        do {
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: dataRepresentation)
            return try SecureEnclaveSyncDeviceKey(privateKey: key)
        } catch let error as SyncError {
            throw error
        } catch {
            if blobCannotBeUsed(error) { return nil }
            throw .cryptographicFailure
        }
    }

    /// `TKErrorCodeInvalidatedDeviceKey` in the CryptoTokenKit header. The Swift name is not in the macOS 26 SDK.
    private static let invalidatedDeviceKeyCode = -10

    private static func blobCannotBeUsed(_ error: any Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == TKError.errorDomain else { return false }
        return ns.code == TKError.Code.corruptedData.rawValue || ns.code == invalidatedDeviceKeyCode
    }

    fileprivate var storedBytes: Data { privateKey.dataRepresentation }

    public func sign(_ message: Data) throws(SyncError) -> Data {
        let raw: Data
        do { raw = try privateKey.signature(for: message).rawRepresentation }
        catch { throw .cryptographicFailure }
        guard raw.count == 64 else { throw .cryptographicFailure }
        return raw
    }

    private init(privateKey: SecureEnclave.P256.Signing.PrivateKey) throws(SyncError) {
        let bytes = privateKey.publicKey.x963Representation
        guard bytes.count == 65, bytes.first == 0x04 else { throw .cryptographicFailure }
        self.privateKey = privateKey
        x = Data(bytes[1..<33])
        y = Data(bytes[33..<65])
    }
}

enum SyncDeviceKeyBlob {
    private static let enclaveKind: UInt8 = 1
    private static let softwareKind: UInt8 = 2

    enum Open {
        case key(any SyncDeviceKey)
        case unusableBlob
    }

    static func open(_ stored: Data) throws(SyncError) -> Open {
        guard let kind = stored.first else { throw .cryptographicFailure }
        let payload = Data(stored.dropFirst())
        guard !payload.isEmpty else { throw .cryptographicFailure }
        if kind == enclaveKind {
            guard SecureEnclave.isAvailable else { throw .cryptographicFailure }
            guard let key = try SecureEnclaveSyncDeviceKey.load(dataRepresentation: payload) else { return .unusableBlob }
            return .key(key)
        }
        if kind == softwareKind, !SecureEnclave.isAvailable {
            return .key(try SoftwareSyncDeviceKey(rawRepresentation: payload))
        }
        throw .cryptographicFailure
    }

    static func make() throws(SyncError) -> (key: any SyncDeviceKey, bytes: Data) {
        if SecureEnclave.isAvailable {
            let key = try SecureEnclaveSyncDeviceKey()
            let payload = key.storedBytes
            guard !payload.isEmpty else { throw .cryptographicFailure }
            return (key, Data([enclaveKind]) + payload)
        }
        let key = try SoftwareSyncDeviceKey()
        let payload = key.rawRepresentation
        guard payload.count == Wire.keySize else { throw .cryptographicFailure }
        return (key, Data([softwareKind]) + payload)
    }
}

public actor KeychainSyncDeviceKeyStore: SyncDeviceKeyStore {
    private let service: String
    private let keychain: any SyncKeychainStore

    public init(bundleIdentifier: String) throws(SyncError) {
        #if DEBUG
        let debugBuild = true
        #else
        let debugBuild = false
        #endif
        try self.init(bundleIdentifier: bundleIdentifier, debugBuild: debugBuild, keychain: SystemSyncKeychain())
    }

    init(bundleIdentifier: String, debugBuild: Bool, keychain: any SyncKeychainStore) throws(SyncError) {
        guard !bundleIdentifier.isEmpty else { throw .invalidPayload }
        service = bundleIdentifier + (debugBuild ? ".debug.ServerSync.DeviceKey" : ".ServerSync.DeviceKey")
        self.keychain = keychain
    }

    public func loadOrCreate(for address: SyncServerAddress) throws(SyncError) -> (key: any SyncDeviceKey, replaced: Bool) {
        if let stored = try keychain.load(service: service, account: address.text) {
            switch try SyncDeviceKeyBlob.open(stored) {
            case .key(let key):
                return (key, false)
            case .unusableBlob:
                let made = try SyncDeviceKeyBlob.make()
                try keychain.store(made.bytes, service: service, account: address.text)
                return (made.key, true)
            }
        }
        let made = try SyncDeviceKeyBlob.make()
        try keychain.store(made.bytes, service: service, account: address.text)
        return (made.key, false)
    }

    public func deleteAll() throws(SyncError) {
        try keychain.delete(service: service, account: nil)
    }
}

public actor KeychainSyncGrantStore: SyncGrantStore {
    private let service: String
    private let keychain: any SyncKeychainStore

    public init(bundleIdentifier: String) throws(SyncError) {
        #if DEBUG
        let debugBuild = true
        #else
        let debugBuild = false
        #endif
        try self.init(bundleIdentifier: bundleIdentifier, debugBuild: debugBuild, keychain: SystemSyncKeychain())
    }

    init(bundleIdentifier: String, debugBuild: Bool, keychain: any SyncKeychainStore) throws(SyncError) {
        guard !bundleIdentifier.isEmpty else { throw .invalidPayload }
        service = bundleIdentifier + (debugBuild ? ".debug.ServerSync.Grants" : ".ServerSync.Grants")
        self.keychain = keychain
    }

    public func load(for accountID: Data) throws(SyncError) -> SyncGrant? {
        guard let data = try keychain.load(service: service, account: try account(accountID)) else { return nil }
        let grant: SyncGrant
        do { grant = try JSONDecoder().decode(SyncGrant.self, from: data) }
        catch { throw .invalidPayload }
        guard grant.accountID == accountID else { throw .invalidPayload }
        return grant
    }

    public func save(_ grant: SyncGrant) throws(SyncError) {
        let data: Data
        do { data = try JSONEncoder().encode(grant) }
        catch { throw .inputOutput }
        try keychain.store(data, service: service, account: try account(grant.accountID))
    }

    public func delete(for accountID: Data) throws(SyncError) {
        try keychain.delete(service: service, account: try account(accountID))
    }

    public func delete(forServer server: String) throws(SyncError) {
        for item in try keychain.loadAll(service: service) {
            guard let grant = try? JSONDecoder().decode(SyncGrant.self, from: item.data) else { continue }
            if grant.server == server || grant.server == nil {
                try keychain.delete(service: service, account: item.account)
            }
        }
    }

    public func deleteAll() throws(SyncError) {
        try keychain.delete(service: service, account: nil)
    }

    private func account(_ id: Data) throws(SyncError) -> String {
        guard id.count == Wire.idSize else { throw .invalidLength }
        return Wire.hex(id)
    }
}
#endif
