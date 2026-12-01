// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
import Foundation

public struct SoftwareSyncDeviceKey: SyncDeviceKey {
    private let privateKey: P256.Signing.PrivateKey
    public let x: Data
    public let y: Data

    public init() throws(SyncError) {
        try self.init(privateKey: P256.Signing.PrivateKey())
    }

    @_spi(SelfTest) public init(rawRepresentation: Data) throws(SyncError) {
        guard rawRepresentation.count == Wire.keySize else { throw .invalidLength }
        do { try self.init(privateKey: try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)) }
        catch let error as SyncError { throw error }
        catch { throw .cryptographicFailure }
    }

    @_spi(SelfTest) public static func verify(signature: Data, message: Data, x: Data, y: Data) -> Bool {
        guard x.count == Wire.keySize, y.count == Wire.keySize, signature.count == 64 else { return false }
        do {
            let key = try P256.Signing.PublicKey(x963Representation: Data([0x04]) + x + y)
            let parsed = try P256.Signing.ECDSASignature(rawRepresentation: signature)
            return key.isValidSignature(parsed, for: message)
        } catch {
            return false
        }
    }

    var rawRepresentation: Data { privateKey.rawRepresentation }

    public func sign(_ message: Data) throws(SyncError) -> Data {
        let raw: Data
        do { raw = try privateKey.signature(for: message).rawRepresentation }
        catch { throw .cryptographicFailure }
        guard raw.count == 64 else { throw .cryptographicFailure }
        return raw
    }

    private init(privateKey: P256.Signing.PrivateKey) throws(SyncError) {
        let bytes = privateKey.publicKey.x963Representation
        guard bytes.count == 65, bytes.first == 0x04 else { throw .cryptographicFailure }
        self.privateKey = privateKey
        x = Data(bytes[1..<33])
        y = Data(bytes[33..<65])
    }
}

public actor MemorySyncDeviceKeyStore: SyncDeviceKeyStore {
    private var keys: [String: SoftwareSyncDeviceKey] = [:]

    public init() {}

    public func loadOrCreate(for address: SyncServerAddress) async throws(SyncError) -> (key: any SyncDeviceKey, replaced: Bool) {
        if let key = keys[address.text] { return (key, false) }
        let key = try SoftwareSyncDeviceKey()
        keys[address.text] = key
        return (key, false)
    }

    public func deleteAll() { keys.removeAll() }
}
#endif
