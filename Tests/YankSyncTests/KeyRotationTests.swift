// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct KeyRotationTests {
    private func sync() throws -> YankSync { YankSync(primitives: try #require(TestBackend.primitives)) }

    @Test func aChainOfOneKeyBehavesAsBefore() throws {
        let sync = try sync()
        let seed = try sync.makeSeed()
        let keys = try sync.accountKeys(seed: seed)
        #expect(keys.epoch == 0)
        #expect(keys.retiredDataKeys.isEmpty)
        #expect(keys.dataKeys == [keys.dataKey])
    }

    @Test func rotationChangesTheAuthorityAndDataKeysOnly() throws {
        let sync = try sync()
        let first = try sync.makeSeed()
        let second = try sync.makeSeed()
        let original = try sync.accountKeys(seed: first)
        let rotated = try sync.accountKeys(seed: first + second)
        #expect(rotated.epoch == 1)
        #expect(rotated.accountID == original.accountID)
        #expect(rotated.pushKey == original.pushKey)
        #expect(rotated.inboxKey == original.inboxKey)
        #expect(rotated.authorityKey != original.authorityKey)
        #expect(rotated.dataKey != original.dataKey)
        #expect(rotated.dataKeys == [rotated.dataKey, original.dataKey])
    }

    @Test func recordsOfEarlierEpochsStillOpen() throws {
        let sync = try sync()
        let first = try sync.makeSeed()
        let original = try sync.accountKeys(seed: first)
        let rotated = try sync.accountKeys(seed: first + sync.makeSeed())
        let id = try SyncRecordID(collection: .account, id: Data(repeating: 1, count: Wire.idSize))
        let sealed = try sync.sealRecord(Data("old".utf8), accountID: original.accountID, dataKey: original.dataKey,
                                         collection: id.collection, recordID: id.id)
        let opened = try sync.openRecord(sealed, accountID: rotated.accountID, dataKeys: rotated.dataKeys,
                                         collection: id.collection, recordID: id.id)
        #expect(opened == Data("old".utf8))
    }

    @Test func theRecoveryKeyOpensTheChainAndNothingElseDoes() throws {
        let sync = try sync()
        let chain = try sync.makeSeed() + sync.makeSeed()
        let recovery = try sync.makeSeed()
        let keys = try sync.recoveryKeys(recovery: recovery)
        let blob = try sync.sealRecoveryBlob(chain: chain, handle: keys.handle, sealKey: keys.sealPublicKey)
        #expect(try sync.openRecoveryBlob(blob, keys: keys) == chain)
        let longer = chain + (try sync.makeSeed())
        let resealed = try sync.sealRecoveryBlob(chain: longer, handle: keys.handle, sealKey: keys.sealPublicKey)
        #expect(try sync.openRecoveryBlob(resealed, keys: keys) == longer)
        let other = try sync.recoveryKeys(recovery: sync.makeSeed())
        #expect(other.handle != keys.handle)
        #expect(throws: SyncError.self) { try sync.openRecoveryBlob(blob, keys: other) }
    }

    @Test func aWrapOpensOnlyForItsRecipientAtItsEpoch() throws {
        let sync = try sync()
        let account = try sync.makeDeviceID()
        let sender = try sync.deviceWrapKeys(secret: sync.makeSeed())
        let recipient = try sync.deviceWrapKeys(secret: sync.makeSeed())
        let stranger = try sync.deviceWrapKeys(secret: sync.makeSeed())
        let key = try sync.makeSeed() + sync.makeSeed()
        let wrapped = try sync.sealKeyWrap(chain: key, epoch: 1, accountID: account, recipient: recipient.publicKey,
                                           sender: sender)
        #expect(try sync.openKeyWrap(wrapped, epoch: 1, accountID: account, recipient: recipient,
                                     sender: sender.publicKey) == key)
        #expect(throws: SyncError.self) {
            try sync.openKeyWrap(wrapped, epoch: 2, accountID: account, recipient: recipient, sender: sender.publicKey)
        }
        #expect(throws: SyncError.self) {
            try sync.openKeyWrap(wrapped, epoch: 1, accountID: account, recipient: stranger, sender: sender.publicKey)
        }
        #expect(throws: SyncError.self) {
            try sync.openKeyWrap(wrapped, epoch: 1, accountID: account, recipient: recipient, sender: stranger.publicKey)
        }
    }

    @Test func theDeviceMacCoversEveryField() throws {
        let sync = try sync()
        let dataKey = try sync.crypto.randomBytes(count: Wire.keySize)
        let account = try sync.makeDeviceID()
        let thumbprint = Data(repeating: 1, count: Wire.keySize)
        let wrapKey = Data(repeating: 2, count: Wire.keySize)
        let mac = try sync.deviceMac(dataKey: dataKey, accountID: account, thumbprint: thumbprint, wrapKey: wrapKey,
                                     name: "Pixel", kind: .app)
        #expect(try sync.deviceMac(dataKey: dataKey, accountID: account, thumbprint: thumbprint, wrapKey: wrapKey,
                                   name: "Pixel", kind: .app) == mac)
        #expect(try sync.deviceMac(dataKey: dataKey, accountID: account, thumbprint: thumbprint, wrapKey: wrapKey,
                                   name: "Pixel 2", kind: .app) != mac)
        #expect(try sync.deviceMac(dataKey: dataKey, accountID: account, thumbprint: thumbprint, wrapKey: wrapKey,
                                   name: "Pixel", kind: .browser) != mac)
        #expect(try sync.deviceMac(dataKey: sync.crypto.randomBytes(count: Wire.keySize), accountID: account,
                                   thumbprint: thumbprint, wrapKey: wrapKey, name: "Pixel", kind: .app) != mac)
    }
}
