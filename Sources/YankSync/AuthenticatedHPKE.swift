// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public extension YankSync {
    func hpkeSeal(_ plaintext: Data, recipientPublicKey: Data, senderPrivateKey: Data,
                  info: Data, aad: Data, ephemeralPrivateKey: Data? = nil) throws(SyncError) -> Data {
        let ephemeral = if let ephemeralPrivateKey { ephemeralPrivateKey } else { try crypto.x25519PrivateKey() }
        let kem = try authEncap(recipientPublicKey: recipientPublicKey, senderPrivateKey: senderPrivateKey,
                                ephemeralPrivateKey: ephemeral)
        let schedule = try hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
        return try kem.enc + crypto.gcmSeal(key: schedule.key, nonce: schedule.baseNonce,
                                             plaintext: plaintext, aad: aad)
    }

    func hpkeOpen(_ sealed: Data, recipientPrivateKey: Data, senderPublicKey: Data,
                  info: Data, aad: Data) throws(SyncError) -> Data {
        guard sealed.count >= Wire.keySize + Wire.tagSize else { throw .invalidLength }
        let enc = Data(sealed.prefix(Wire.keySize))
        let sharedSecret = try authDecap(enc: enc, recipientPrivateKey: recipientPrivateKey,
                                         senderPublicKey: senderPublicKey)
        let schedule = try hpkeKeySchedule(sharedSecret: sharedSecret, info: info)
        return try crypto.gcmOpen(key: schedule.key, nonce: schedule.baseNonce,
                                  ciphertext: Data(sealed.dropFirst(Wire.keySize)), aad: aad)
    }
}

extension YankSync {
    private static let hpkePrefix = Data("HPKE-v1".utf8)
    private static let kemSuite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
    private static let hpkeSuite = Data("HPKE".utf8) + Wire.integer(UInt16(0x0020)) +
        Wire.integer(UInt16(0x0001)) + Wire.integer(UInt16(0x0002))
    private static let authMode: UInt8 = 0x02

    @_spi(SelfTest) public func labeledExtract(suite: Data, salt: Data = Data(), label: String, ikm: Data) throws(SyncError) -> Data {
        try crypto.hkdfExtract(salt: salt, ikm: Self.hpkePrefix + suite + Data(label.utf8) + ikm)
    }

    func labeledExpand(suite: Data, prk: Data, label: String, info: Data, count: UInt16) throws(SyncError) -> Data {
        try crypto.hkdfExpand(prk: prk,
                              info: Wire.integer(count) + Self.hpkePrefix + suite + Data(label.utf8) + info,
                              count: Int(count))
    }

    @_spi(SelfTest) public func authEncap(recipientPublicKey: Data, senderPrivateKey: Data,
                   ephemeralPrivateKey: Data) throws(SyncError) -> (enc: Data, sharedSecret: Data) {
        let enc = try crypto.x25519PublicKey(privateKey: ephemeralPrivateKey)
        let senderPublicKey = try crypto.x25519PublicKey(privateKey: senderPrivateKey)
        let dh = try crypto.x25519SharedSecret(privateKey: ephemeralPrivateKey, publicKey: recipientPublicKey) +
            crypto.x25519SharedSecret(privateKey: senderPrivateKey, publicKey: recipientPublicKey)
        return try (enc, extractAndExpand(dh: dh, context: enc + recipientPublicKey + senderPublicKey))
    }

    func authDecap(enc: Data, recipientPrivateKey: Data, senderPublicKey: Data) throws(SyncError) -> Data {
        let recipientPublicKey = try crypto.x25519PublicKey(privateKey: recipientPrivateKey)
        let dh = try crypto.x25519SharedSecret(privateKey: recipientPrivateKey, publicKey: enc) +
            crypto.x25519SharedSecret(privateKey: recipientPrivateKey, publicKey: senderPublicKey)
        return try extractAndExpand(dh: dh, context: enc + recipientPublicKey + senderPublicKey)
    }

    private func extractAndExpand(dh: Data, context: Data) throws(SyncError) -> Data {
        let suite = Self.kemSuite
        let prk = try labeledExtract(suite: suite, label: "eae_prk", ikm: dh)
        return try labeledExpand(suite: suite, prk: prk, label: "shared_secret", info: context, count: UInt16(Wire.keySize))
    }

    @_spi(SelfTest) public func hpkeKeySchedule(sharedSecret: Data, info: Data) throws(SyncError) -> (
        context: Data, secret: Data, key: Data, baseNonce: Data, exporterSecret: Data
    ) {
        let suite = Self.hpkeSuite
        let pskIDHash = try labeledExtract(suite: suite, label: "psk_id_hash", ikm: Data())
        let infoHash = try labeledExtract(suite: suite, label: "info_hash", ikm: info)
        let context = Data([Self.authMode]) + pskIDHash + infoHash
        let secret = try labeledExtract(suite: suite, salt: sharedSecret, label: "secret", ikm: Data())
        let key = try labeledExpand(suite: suite, prk: secret, label: "key", info: context, count: UInt16(Wire.keySize))
        let nonce = try labeledExpand(suite: suite, prk: secret, label: "base_nonce", info: context, count: UInt16(Wire.nonceSize))
        let exporterSecret = try labeledExpand(suite: suite, prk: secret, label: "exp", info: context, count: UInt16(Wire.keySize))
        return (context, secret, key, nonce, exporterSecret)
    }

    @_spi(SelfTest) public func hpkeExport(exporterSecret: Data, context: Data, count: Int) throws(SyncError) -> Data {
        guard let width = UInt16(exactly: count) else { throw .invalidLength }
        return try labeledExpand(suite: Self.hpkeSuite, prk: exporterSecret, label: "sec", info: context, count: width)
    }
}
