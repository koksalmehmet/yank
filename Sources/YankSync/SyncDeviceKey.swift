// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public protocol SyncDeviceKey: Sendable {
    var x: Data { get }
    var y: Data { get }
    func sign(_ message: Data) throws(SyncError) -> Data
}

public protocol SyncDeviceKeyStore: Sendable {
    func loadOrCreate(for address: SyncServerAddress) async throws(SyncError) -> (key: any SyncDeviceKey, replaced: Bool)
    func deleteAll() async throws(SyncError)
}

public struct SyncGrant: Codable, Equatable, Sendable {
    public let accountID: Data
    public let accessToken: String
    public let expiresAt: UInt64
    public let refreshToken: String
    public let grantID: String
    public let name: String
    public let server: String?

    public init(accountID: Data, accessToken: String, expiresAt: UInt64, refreshToken: String,
                grantID: String, name: String, server: String? = nil) {
        self.accountID = accountID
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.refreshToken = refreshToken
        self.grantID = grantID
        self.name = name
        self.server = server
    }
}

public protocol SyncGrantStore: Sendable {
    func load(for accountID: Data) async throws(SyncError) -> SyncGrant?
    func save(_ grant: SyncGrant) async throws(SyncError)
    func delete(for accountID: Data) async throws(SyncError)
    func delete(forServer server: String) async throws(SyncError)
    func deleteAll() async throws(SyncError)
}

public actor MemorySyncGrantStore: SyncGrantStore {
    private var grants: [Data: SyncGrant] = [:]

    public init() {}

    public func load(for accountID: Data) async throws(SyncError) -> SyncGrant? { grants[accountID] }

    public func save(_ grant: SyncGrant) async throws(SyncError) { grants[grant.accountID] = grant }

    public func delete(for accountID: Data) async throws(SyncError) { grants[accountID] = nil }

    public func delete(forServer server: String) {
        grants = grants.filter { _, grant in
            if let recorded = grant.server { return recorded != server }
            return false
        }
    }

    public func deleteAll() { grants.removeAll() }
}

func validDeviceName(_ name: String) -> Bool {
    let count = name.utf8.count
    guard (1...64).contains(count) else { return false }
    return name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
}

enum SyncForm {
    static let contentType = "application/x-www-form-urlencoded"

    static func body(_ fields: [(String, String)]) -> Data {
        var bytes = Data()
        for (index, field) in fields.enumerated() {
            if index > 0 { bytes.append(0x26) }
            appendEscaped(field.0, to: &bytes)
            bytes.append(0x3d)
            appendEscaped(field.1, to: &bytes)
        }
        return bytes
    }

    private static func appendEscaped(_ text: String, to bytes: inout Data) {
        for byte in text.utf8 {
            if isUnreserved(byte) {
                bytes.append(byte)
            } else {
                bytes.append(0x25)
                bytes.append(hex(byte >> 4))
                bytes.append(hex(byte & 0x0f))
            }
        }
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        byte == 0x2d || byte == 0x2e || byte == 0x5f || byte == 0x7e
            || (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
    }

    private static func hex(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? nibble + 0x30 : nibble - 10 + 0x41
    }
}

@_spi(SelfTest) public enum SyncDPoP {
    public static func jwkJSON(x: Data, y: Data) throws(SyncError) -> String {
        guard x.count == Wire.keySize, y.count == Wire.keySize else { throw .invalidLength }
        return "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"\(Wire.base64URL(x))\",\"y\":\"\(Wire.base64URL(y))\"}"
    }

    public static func proof(key: any SyncDeviceKey, sync: YankSync, method: String, htu: String, iat: UInt64,
                             jti: Data, accessToken: String?, nonce: String?) throws(SyncError) -> String {
        let jtiText = Wire.base64URL(jti)
        guard jti.count >= 16, jtiText.utf8.count <= 64, iat <= UInt64(Int64.max) else { throw .invalidLength }
        guard method.utf8.allSatisfy({ (0x41...0x5a).contains($0) }), !method.isEmpty else { throw .invalidLength }
        try jsonText(htu)
        let jwk = try jwkJSON(x: key.x, y: key.y)
        let header = "{\"typ\":\"dpop+jwt\",\"alg\":\"ES256\",\"jwk\":\(jwk)}"
        var payload = "{\"jti\":\"\(jtiText)\",\"htm\":\"\(method)\",\"htu\":\"\(htu)\",\"iat\":\(iat)"
        if let accessToken {
            guard !accessToken.isEmpty, accessToken.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
                throw .invalidLength
            }
            payload += ",\"ath\":\"\(try sync.accessTokenAth(accessToken))\""
        }
        if let nonce {
            try jsonText(nonce)
            payload += ",\"nonce\":\"\(nonce)\""
        }
        payload += "}"
        let signingInput = Wire.base64URL(Data(header.utf8)) + "." + Wire.base64URL(Data(payload.utf8))
        let signature = try key.sign(Data(signingInput.utf8))
        guard signature.count == 64 else { throw .cryptographicFailure }
        let compact = signingInput + "." + Wire.base64URL(signature)
        guard compact.utf8.count <= 8 * 1024 else { throw .payloadTooLarge }
        return compact
    }

    private static func jsonText(_ text: String) throws(SyncError) {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x22 && $0 != 0x5c && $0 != 0x7f }) else {
            throw .invalidLength
        }
    }
}
