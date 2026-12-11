// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncError: Error, Equatable, Sendable {
    case invalidLength
    case invalidVersion
    case invalidFraming
    case invalidAddress
    case randomFailure
    case cryptographicFailure
    case authenticationFailed
    case invalidPublicKey
    case invalidCode
    case invalidCodeLength
    case invalidCheckCharacters
    case wrongCode
    case wrongConfirmation
    case ambiguousConfirmation
    case responseMismatch
    case senderKeyMismatch
    case expired
    case invalidExpiry
    case invalidRecord
    case invalidPadding
    case invalidFileDescriptor
    case invalidChunk
    case fileLengthMismatch
    case fileHashMismatch
    case cancelled
    case inputOutput
    case invalidPayload
    case payloadTooLarge
    case inboxNeedsAnotherDevice
}

public protocol SyncSHA256: Sendable {
    mutating func update(_ bytes: Data) throws(SyncError)
    mutating func finalize() throws(SyncError) -> Data
}

public protocol SyncPrimitives: Sendable {
    func randomBytes(count: Int) throws(SyncError) -> Data
    func makeSHA256() throws(SyncError) -> any SyncSHA256
    func hkdfExtract(salt: Data, ikm: Data) throws(SyncError) -> Data
    func hkdfExpand(prk: Data, info: Data, count: Int) throws(SyncError) -> Data
    func gcmSeal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws(SyncError) -> Data
    func gcmOpen(key: Data, nonce: Data, ciphertext: Data, aad: Data) throws(SyncError) -> Data
    func x25519PrivateKey() throws(SyncError) -> Data
    func x25519PublicKey(privateKey: Data) throws(SyncError) -> Data
    func x25519SharedSecret(privateKey: Data, publicKey: Data) throws(SyncError) -> Data
}

public extension SyncPrimitives {
    func sha256(_ bytes: Data) throws(SyncError) -> Data {
        var hash = try makeSHA256()
        try hash.update(bytes)
        return try hash.finalize()
    }
}

public struct YankSync: Sendable {
    let crypto: any SyncPrimitives

    public init(primitives: any SyncPrimitives) {
        crypto = primitives
    }
}

@_spi(SelfTest) public enum Wire {
    static let version: UInt8 = 1
    static let nonceSize = 12
    static let tagSize = 16
    static let keySize = 32
    static let idSize = 16
    static let seedSize = 20
    /// A key chain holds the account's original seed and the newest 15 others: at most 16 keys. Past that, a
    /// rotation drops the key after the original one.
    static let maxChainLength = 16

    static func isKeyChainSize(_ count: Int) -> Bool {
        count >= seedSize && count % seedSize == 0 && count <= seedSize * maxChainLength
    }

    /// How many keys the chain of an account that has rotated `epoch` times holds.
    static func chainLength(epoch: Int) -> Int {
        epoch >= maxChainLength - 1 ? maxChainLength : epoch + 1
    }

    /// The keys of a chain, oldest first. The chain must have a valid size.
    static func chainKeys(_ chain: Data) -> [Data] {
        stride(from: 0, to: chain.count, by: seedSize).map {
            Data(chain[chain.startIndex + $0..<chain.startIndex + $0 + seedSize])
        }
    }

    @_spi(SelfTest) public static func integer<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    @_spi(SelfTest) public static func frame(_ fields: [Data]) throws(SyncError) -> Data {
        var result = Data()
        for field in fields {
            guard let length = UInt32(exactly: field.count) else { throw .invalidLength }
            result.append(integer(length))
            result.append(field)
        }
        return result
    }

    static func fields(_ bytes: Data, sizes: Int...) throws(SyncError) -> [Data] {
        var remainder = bytes[...]
        var fields: [Data] = []
        for size in sizes {
            guard remainder.count >= 4,
                  readInteger(remainder.prefix(4), as: UInt32.self) == size,
                  remainder.count - 4 >= size
            else { throw .invalidFraming }
            remainder = remainder.dropFirst(4)
            fields.append(Data(remainder.prefix(size)))
            remainder = remainder.dropFirst(size)
        }
        guard remainder.isEmpty else { throw .invalidFraming }
        return fields
    }

    @_spi(SelfTest) public static func readInteger<T: FixedWidthInteger>(_ bytes: Data, as: T.Type) -> T {
        bytes.reduce(0) { ($0 << 8) | T($1) }
    }

    @_spi(SelfTest) public static func labeled(_ label: String, _ fields: Data...) throws(SyncError) -> Data {
        try frame([Data("yank-sync/1/\(label)".utf8)] + fields)
    }

    static func checkVersion(_ message: Data) throws(SyncError) {
        guard let versionByte = message.first else { throw .invalidLength }
        guard versionByte == version else { throw .invalidVersion }
    }

    @_spi(SelfTest) public static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", Int($0)) }.joined()
    }

    @_spi(SelfTest) public static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    @_spi(SelfTest) public static func readBase64URL(_ text: String) -> Data? {
        readBase64URL(text, count: text.prefix { $0 != "=" }.utf8.count * 3 / 4)
    }

    static func base64URLLength(byteCount: Int) -> Int {
        (byteCount * 8 + 5) / 6
    }

    @_spi(SelfTest) public static func readBase64URL(_ text: String, count: Int) -> Data? {
        let unpadded = String(text.prefix { $0 != "=" })
        let length = unpadded.utf8.count
        guard length == base64URLLength(byteCount: count) else { return nil }
        let padding = (4 - length % 4) % 4
        let suffix = String(repeating: "=", count: padding)
        guard text == unpadded || text == unpadded + suffix else { return nil }
        let base64 = unpadded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: base64 + suffix),
              bytes.count == count, base64URL(bytes) == unpadded else { return nil }
        return bytes
    }
}

extension YankSync {
    @_spi(SelfTest) public func sealingMaterial(key: Data, salt: Data, info: Data) throws(SyncError) -> (key: Data, nonce: Data) {
        guard key.count == Wire.keySize, salt.count == Wire.keySize else { throw .invalidLength }
        let prk = try crypto.hkdfExtract(salt: salt, ikm: key)
        let material = try crypto.hkdfExpand(prk: prk, info: info, count: Wire.keySize + Wire.nonceSize)
        return (Data(material.prefix(Wire.keySize)), Data(material.dropFirst(Wire.keySize)))
    }
}
