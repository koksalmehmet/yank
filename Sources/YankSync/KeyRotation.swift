// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// What the recovery key gives: the handle the server files the blob under, the key pair that every rotation
/// seals the new key chain to, and the key pair that proves the right to sign in with it.
struct RecoveryKeys: Sendable {
    let handle: Data
    let sealPrivateKey: Data
    let sealPublicKey: Data
    let authorityKey: Data
    let authorityPublicKey: Data
}

/// How a chain that a rotation sent relates to the chain a device keeps.
enum KeyChainPlace: Equatable {
    /// The sent chain starts with another original key, so it belongs to another account.
    case foreign
    /// Every key of the sent chain is a key the device holds: the wrap is the chain it has, or an older one.
    case held
    /// The device's newest key is in the sent chain at `position`, which is not the last. A device that vouches for
    /// the sender must do so with the data key of that key.
    case behind(position: Int)
    /// The device's newest key is not in the sent chain: the slide dropped it, so nobody can vouch for the sender.
    case lost
}

/// A device's long-term key pair for receiving a new account key.
struct DeviceWrapKeys: Sendable {
    let privateKey: Data
    let publicKey: Data
}

extension YankSync {
    static let recoveryHandleSize = 16

    func recoveryKeys(recovery: Data) throws(SyncError) -> RecoveryKeys {
        guard recovery.count == Wire.seedSize else { throw .invalidLength }
        let prk = try crypto.hkdfExtract(salt: Data("yank-sync/1/recovery".utf8), ikm: recovery)
        let sealPrivateKey = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("recovery-seal-key"), count: Wire.keySize)
        let authorityKey = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("recovery-authority-key"), count: Wire.keySize)
        return try RecoveryKeys(
            handle: crypto.hkdfExpand(prk: prk, info: Wire.labeled("recovery-handle"), count: Self.recoveryHandleSize),
            sealPrivateKey: sealPrivateKey, sealPublicKey: crypto.x25519PublicKey(privateKey: sealPrivateKey),
            authorityKey: authorityKey, authorityPublicKey: crypto.x25519PublicKey(privateKey: authorityKey))
    }

    /// The key chain sealed to the recovery seal key, so that any device can make a new blob at a rotation and
    /// only the holder of the recovery key can open it. The sender key pair is made for this one blob and its
    /// public half leads the blob: `senderPublicKey (32) ‖ hpke enc (32) ‖ ciphertext`.
    func sealRecoveryBlob(chain: Data, handle: Data, sealKey: Data) throws(SyncError) -> Data {
        guard Wire.isKeyChainSize(chain.count) else { throw .invalidLength }
        let senderPrivateKey = try crypto.x25519PrivateKey()
        let info = try Wire.labeled("recovery-blob", handle)
        return try crypto.x25519PublicKey(privateKey: senderPrivateKey)
            + hpkeSeal(chain, recipientPublicKey: sealKey, senderPrivateKey: senderPrivateKey, info: info, aad: info)
    }

    func openRecoveryBlob(_ blob: Data, keys: RecoveryKeys) throws(SyncError) -> Data {
        guard blob.count > Wire.keySize else { throw .invalidLength }
        let info = try Wire.labeled("recovery-blob", keys.handle)
        let chain = try hpkeOpen(Data(blob.dropFirst(Wire.keySize)), recipientPrivateKey: keys.sealPrivateKey,
                                 senderPublicKey: Data(blob.prefix(Wire.keySize)), info: info, aad: info)
        guard Wire.isKeyChainSize(chain.count) else { throw .invalidLength }
        return chain
    }

    /// The mac with which a device vouches for the recovery data it stores: the account's data key makes it, so
    /// the server cannot swap the recovery seal key for one of its own.
    func recoveryMac(dataKey: Data, accountID: Data, handle: Data, authorityPublicKey: Data, sealKey: Data)
        throws(SyncError) -> Data {
        try hmacSHA256(key: dataKey, message: Wire.labeled("recovery-mac", accountID, handle, authorityPublicKey, sealKey))
    }

    /// Names a device in the server's device list, so that its entry in the encrypted device list can be matched
    /// to it without the server learning anything.
    func deviceRef(deviceID: Data) throws(SyncError) -> Data {
        try crypto.sha256(Wire.labeled("device-ref", deviceID))
    }

    /// The data key of one key of a chain, whichever place it has in the chain.
    func dataKey(ofKey key: Data) throws(SyncError) -> Data {
        try crypto.hkdfExpand(prk: seedPRK(key), info: Wire.labeled("data-key"), count: Wire.keySize)
    }

    /// The device's wrap key pair, derived from a secret the device keeps in its keychain or keystore.
    func deviceWrapKeys(secret: Data) throws(SyncError) -> DeviceWrapKeys {
        guard secret.count == Wire.seedSize else { throw .invalidLength }
        let prk = try crypto.hkdfExtract(salt: Data("yank-sync/1/device-wrap".utf8), ikm: secret)
        let privateKey = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("device-wrap-key"), count: Wire.keySize)
        return try DeviceWrapKeys(privateKey: privateKey, publicKey: crypto.x25519PublicKey(privateKey: privateKey))
    }

    /// The mac with which an approving device vouches for another device's wrap key. The server never
    /// holds `dataKey`, so it cannot make one.
    func deviceMac(dataKey: Data, accountID: Data, thumbprint: Data, wrapKey: Data, name: String,
                   kind: SyncDeviceKind) throws(SyncError) -> Data {
        try hmacSHA256(key: dataKey, message: Wire.labeled("device-mac", accountID, thumbprint, wrapKey,
                                                           Data(name.utf8), Data(kind.rawValue.utf8)))
    }

    /// The whole key chain after `epoch` rotations (`epoch + 1` keys, at most 16), sealed to one device by the
    /// device that rotated. Any wrap brings a device up to date, as long as it missed no more than 14 rotations.
    func sealKeyWrap(chain: Data, epoch: Int, accountID: Data, recipient: Data, sender: DeviceWrapKeys)
        throws(SyncError) -> Data {
        guard let number = Self.wrapEpoch(epoch), chain.count == Wire.seedSize * Wire.chainLength(epoch: epoch)
        else { throw .invalidLength }
        let info = try keyWrapInfo(accountID: accountID, epoch: number, recipient: recipient, sender: sender.publicKey)
        return try hpkeSeal(Wire.frame([Wire.integer(number), chain]), recipientPublicKey: recipient,
                            senderPrivateKey: sender.privateKey, info: info, aad: info)
    }

    func openKeyWrap(_ wrapped: Data, epoch: Int, accountID: Data, recipient: DeviceWrapKeys, sender: Data)
        throws(SyncError) -> Data {
        guard let number = Self.wrapEpoch(epoch) else { throw .invalidLength }
        let info = try keyWrapInfo(accountID: accountID, epoch: number, recipient: recipient.publicKey, sender: sender)
        let plain = try hpkeOpen(wrapped, recipientPrivateKey: recipient.privateKey, senderPublicKey: sender,
                                 info: info, aad: info)
        let fields = try Wire.fields(plain, sizes: MemoryLayout<UInt32>.size,
                                     Wire.seedSize * Wire.chainLength(epoch: epoch))
        guard Wire.readInteger(fields[0], as: UInt32.self) == number else { throw .invalidPayload }
        return fields[1]
    }

    /// The epoch of a rotation as the four bytes a wrap carries. A rotation is epoch 1 or later, and the server
    /// refuses an epoch past the largest 32-bit signed integer.
    private static func wrapEpoch(_ epoch: Int) -> UInt32? {
        guard epoch >= 1, epoch <= Int(Int32.max) else { return nil }
        return UInt32(exactly: epoch)
    }

    /// The chain after a rotation that adds `key`. A chain that already has 16 keys slides: the key after the
    /// original one is dropped, and the original key stays because the account id and the inbox keys come from it.
    func chainAfterRotation(_ chain: Data, adding key: Data) throws(SyncError) -> Data {
        guard Wire.isKeyChainSize(chain.count), key.count == Wire.seedSize else { throw .invalidLength }
        guard chain.count == Wire.seedSize * Wire.maxChainLength else { return chain + key }
        return Data(chain.prefix(Wire.seedSize)) + Data(chain.dropFirst(Wire.seedSize * 2)) + key
    }

    /// Where the newest key of `held`, the chain a device keeps, stands in `received`, the chain a rotation sent it.
    /// The checks run in this order, so that a wrap that was replayed or sent by someone else never makes the device
    /// give up its keys: the original key must match, a chain made only of held keys is old, and only then does a
    /// missing newest key mean that the chain slid past the device. Throws when `received` has new keys but does not
    /// continue `held`: the keys before the one that `held` ends with must be keys `held` has, in the same order.
    func keyChainPlace(of held: Data, in received: Data) throws(SyncError) -> KeyChainPlace {
        guard Wire.isKeyChainSize(held.count), Wire.isKeyChainSize(received.count) else { throw .invalidLength }
        let own = Wire.chainKeys(held)
        let sent = Wire.chainKeys(received)
        guard Self.sameBytes(sent[0], own[0]) else { return .foreign }
        if sent.allSatisfy({ key in own.contains { Self.sameBytes($0, key) } }) { return .held }
        guard let position = sent.firstIndex(where: { Self.sameBytes($0, own[own.count - 1]) }) else { return .lost }
        var next = 0
        for key in sent[..<position] {
            guard let found = own[next...].firstIndex(where: { Self.sameBytes($0, key) }) else {
                throw .authenticationFailed
            }
            next = found + 1
        }
        return .behind(position: position)
    }

    private func keyWrapInfo(accountID: Data, epoch: UInt32, recipient: Data, sender: Data) throws(SyncError) -> Data {
        try Wire.labeled("key-wrap", accountID, Wire.integer(epoch), recipient, sender)
    }
}
