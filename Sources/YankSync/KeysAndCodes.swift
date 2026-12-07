// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct AccountKeys: Sendable {
    public let accountID: Data
    public let authorityKey: Data
    public let dataKey: Data
    public let pushKey: Data
    public let inboxKey: Data
    let xwingSeed: Data
    /// Data keys of earlier key epochs, newest first. A record is sealed under `dataKey`; a reader that
    /// tries `dataKeys` in order opens records of every epoch.
    public let retiredDataKeys: [Data]
    /// Zero until the key has been rotated.
    public let epoch: Int

    init(accountID: Data, authorityKey: Data, dataKey: Data, pushKey: Data, inboxKey: Data, xwingSeed: Data,
         retiredDataKeys: [Data] = [], epoch: Int = 0) {
        self.accountID = accountID
        self.authorityKey = authorityKey
        self.dataKey = dataKey
        self.pushKey = pushKey
        self.inboxKey = inboxKey
        self.xwingSeed = xwingSeed
        self.retiredDataKeys = retiredDataKeys
        self.epoch = epoch
    }

    public var dataKeys: [Data] { [dataKey] + retiredDataKeys }

    public var accountHeader: String { Wire.hex(accountID) }
}

public extension YankSync {
    func makeSeed() throws(SyncError) -> Data {
        try crypto.randomBytes(count: Wire.seedSize)
    }

    func makeDeviceID() throws(SyncError) -> Data {
        try crypto.randomBytes(count: Wire.idSize)
    }

    /// The keys of an account. `seed` is a key chain: one 20-byte seed per epoch, the original first.
    /// Identity, push and inbox keys stay with the first seed; the authority and data keys follow the last.
    func accountKeys(seed: Data) throws(SyncError) -> AccountKeys {
        guard Wire.isKeyChainSize(seed.count) else { throw .invalidLength }
        let chain = stride(from: 0, to: seed.count, by: Wire.seedSize).map { Data(seed[$0..<$0 + Wire.seedSize]) }
        let first = try accountKeys(prk: seedPRK(chain[0]))
        guard chain.count > 1 else { return first }
        let last = try accountKeys(prk: seedPRK(chain[chain.count - 1]))
        var retired: [Data] = []
        for earlier in chain.dropLast().reversed() {
            retired.append(try accountKeys(prk: seedPRK(earlier)).dataKey)
        }
        return AccountKeys(accountID: first.accountID, authorityKey: last.authorityKey, dataKey: last.dataKey,
                           pushKey: first.pushKey, inboxKey: first.inboxKey, xwingSeed: first.xwingSeed,
                           retiredDataKeys: retired, epoch: chain.count - 1)
    }

    func recoveryKey(seed: Data) throws(SyncError) -> String {
        guard seed.count == Wire.seedSize else { throw .invalidLength }
        return try checkedCode(seed, characters: 32, checkLabel: "recovery-check", checkCount: 4)
    }

    func readRecoveryKey(_ text: String) throws(SyncError) -> Data {
        try readCode(text, characters: 32, checkLabel: "recovery-check", checkCount: 4)
    }
}

extension YankSync {
    @_spi(SelfTest) public func seedPRK(_ seed: Data) throws(SyncError) -> Data {
        guard seed.count == Wire.seedSize else { throw .invalidLength }
        return try crypto.hkdfExtract(salt: Data("yank-sync/1/seed".utf8), ikm: seed)
    }

    @_spi(SelfTest) public func accessKey(seed: Data) throws(SyncError) -> Data {
        try crypto.hkdfExpand(prk: seedPRK(seed), info: Wire.labeled("access-key"), count: Wire.keySize)
    }

    @_spi(SelfTest) public func accessTokenAth(_ token: String) throws(SyncError) -> String {
        Wire.base64URL(try crypto.sha256(Data(token.utf8)))
    }

    @_spi(SelfTest) public func hmacSHA256(key: Data, message: Data) throws(SyncError) -> Data {
        let block = 64
        var keyBytes = key
        if keyBytes.count > block { keyBytes = try crypto.sha256(keyBytes) }
        if keyBytes.count < block { keyBytes.append(Data(repeating: 0, count: block - keyBytes.count)) }
        var inner = Data(count: block)
        var outer = Data(count: block)
        for index in 0..<block {
            inner[index] = keyBytes[index] ^ 0x36
            outer[index] = keyBytes[index] ^ 0x5c
        }
        inner.append(message)
        outer.append(try crypto.sha256(inner))
        return try crypto.sha256(outer)
    }

    @_spi(SelfTest) public func authorityProof(authorityKey: Data, serverPublicKey: Data, accountID: Data,
                                              challengeID: Data, thumbprint: Data, serverAddress: Data) throws(SyncError) -> Data {
        guard authorityKey.count == Wire.keySize, serverPublicKey.count == Wire.keySize,
              accountID.count == Wire.idSize, challengeID.count == Wire.idSize, thumbprint.count == Wire.keySize,
              !serverAddress.isEmpty else { throw .invalidLength }
        let shared = try crypto.x25519SharedSecret(privateKey: authorityKey, publicKey: serverPublicKey)
        let prk = try crypto.hkdfExtract(salt: Data("yank-sync/1/authority-proof".utf8), ikm: shared)
        let proofKey = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("authority-proof-key"), count: Wire.keySize)
        let input = try Wire.labeled("authority-proof", accountID, challengeID, thumbprint, serverAddress)
        return try hmacSHA256(key: proofKey, message: input)
    }

    @_spi(SelfTest) public func inboxXWingSeed(seed: Data) throws(SyncError) -> Data {
        try crypto.hkdfExpand(prk: seedPRK(seed), info: Wire.labeled("inbox-xwing-seed"), count: Wire.keySize)
    }

    func accountKeys(prk: Data) throws(SyncError) -> AccountKeys {
        try AccountKeys(
            accountID: crypto.hkdfExpand(prk: prk, info: Wire.labeled("account-id"), count: Wire.idSize),
            authorityKey: crypto.hkdfExpand(prk: prk, info: Wire.labeled("authority-key"), count: Wire.keySize),
            dataKey: crypto.hkdfExpand(prk: prk, info: Wire.labeled("data-key"), count: Wire.keySize),
            pushKey: crypto.hkdfExpand(prk: prk, info: Wire.labeled("push-key"), count: Wire.keySize),
            inboxKey: crypto.hkdfExpand(prk: prk, info: Wire.labeled("inbox-key"), count: Wire.keySize),
            xwingSeed: crypto.hkdfExpand(prk: prk, info: Wire.labeled("inbox-xwing-seed"), count: Wire.keySize)
        )
    }

    func checkedCode(_ bytes: Data, characters: Int, checkLabel: String, checkCount: Int) throws(SyncError) -> String {
        let body = Code.encode(bytes, count: characters)
        let check = try crypto.sha256(Wire.labeled(checkLabel, bytes))
        return Code.grouped(body + Code.encode(check, count: checkCount))
    }

    func readCode(_ text: String, characters: Int, checkLabel: String, checkCount: Int) throws(SyncError) -> Data {
        let digits = try Code.read(text, count: characters + checkCount)
        let bytes = Code.pack(digits.prefix(characters))
        let hash = try crypto.sha256(Wire.labeled(checkLabel, bytes))
        let expected = Code.digits(hash, count: checkCount)
        guard digits.suffix(checkCount).elementsEqual(expected) else { throw .invalidCheckCharacters }
        return bytes
    }
}

enum Code {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    private static let values = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, UInt8($0.offset)) })

    static func read(_ text: String, count: Int) throws(SyncError) -> [UInt8] {
        var digits: [UInt8] = []
        for byte in text.utf8 {
            let upper = (97...122).contains(byte) ? byte - 32 : byte
            switch upper {
            case 9...13, 32, 45: continue
            case 79: digits.append(0)
            case 73, 76: digits.append(1)
            default:
                guard let digit = values[upper] else { throw .invalidCode }
                digits.append(digit)
            }
            guard digits.count <= count else { throw .invalidCodeLength }
        }
        guard digits.count == count else { throw .invalidCodeLength }
        return digits
    }

    static func pack(_ digits: some Sequence<UInt8>) -> Data {
        var bytes = Data()
        var buffer: UInt16 = 0
        var bits = 0
        for digit in digits {
            buffer = (buffer << 5) | UInt16(digit)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8(truncatingIfNeeded: buffer >> bits))
            }
        }
        if bits != 0 { bytes.append(UInt8(truncatingIfNeeded: buffer << (8 - bits))) }
        return bytes
    }

    static func digits(_ bytes: Data, count: Int) -> [UInt8] {
        var digits: [UInt8] = []
        var buffer: UInt16 = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt16(byte)
            bits += 8
            while bits >= 5, digits.count < count {
                bits -= 5
                digits.append(UInt8((buffer >> bits) & 31))
            }
            if digits.count == count { break }
        }
        return digits
    }

    static func encode(_ bytes: Data, count: Int) -> [UInt8] {
        digits(bytes, count: count).map { alphabet[Int($0)] }
    }

    static func character(_ value: UInt8) throws(SyncError) -> UInt8 {
        guard Int(value) < alphabet.count else { throw .invalidCode }
        return alphabet[Int(value)]
    }

    static func grouped(_ letters: [UInt8]) -> String {
        let groups = stride(from: 0, to: letters.count, by: 4).map {
            String(decoding: letters.dropFirst($0).prefix(4), as: UTF8.self)
        }
        return groups.joined(separator: "-")
    }
}
