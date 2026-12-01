// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct SealedObjectsTests {
    @Test(arguments: [
        [0, 256], [1, 256], [251, 256], [252, 256], [253, 512],
        [4091, 4096], [4092, 4096], [4093, 4608], [4096, 4608], [4097, 4608],
        [5000, 5120], [65536, 73728], [1000000, 1048576]
    ])
    func paddingBoundaries(_ pair: [Int]) throws {
        let original = Data(repeating: 0x41, count: pair[0])
        let padded = try YankSync.padRecord(original)
        #expect(padded.count >= original.count + 4)
        #expect(padded.count == pair[1])
        #expect(try YankSync.unpadRecord(padded) == original)
    }

    @Test func rejectsInvalidPadding() throws {
        let padded = try YankSync.padRecord(Data("{}".utf8))
        #expect(throws: SyncError.invalidPadding) { try YankSync.unpadRecord(padded.dropLast()) }
        #expect(throws: SyncError.invalidPadding) { try YankSync.unpadRecord(padded.dropLast() + Data([1])) }
        #expect(throws: SyncError.invalidPadding) { try YankSync.unpadRecord(Data([0xff]) + padded.dropFirst()) }
        #expect(throws: SyncError.invalidPadding) { try YankSync.unpadRecord(padded + Data(count: 256)) }
    }

    @Test func recordBindsEveryField() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let keys = try sync.accountKeys(seed: Data(count: 20))
        let id = Data(repeating: 7, count: 16)
        let collection = Data("clips".utf8)
        let json = Data("{\"text\":\"Yank\"}".utf8)
        let sealed = try sync.sealRecord(json, accountID: keys.accountID, dataKey: keys.dataKey,
                                         collection: .clips, recordID: id)
        #expect(try sync.openRecord(sealed, accountID: keys.accountID, dataKey: keys.dataKey,
                                    collection: .clips, recordID: id) == json)
        #expect(throws: SyncError.invalidVersion) {
            try sync.openRecord(SealedSyncRecord(writeSalt: sealed.writeSalt, ciphertext: changed(sealed.ciphertext)),
                                 accountID: keys.accountID, dataKey: keys.dataKey, collection: .clips, recordID: id)
        }
        #expect(throws: SyncError.invalidRecord) {
            try sync.sealRecord(json, accountID: keys.accountID, dataKey: keys.dataKey, collection: .account, recordID: id)
        }

        let info = try sync.recordInfo(collection: .clips, recordID: id)
        let aad = try sync.recordAAD(accountID: keys.accountID, collection: .clips, recordID: id, writeSalt: sealed.writeSalt)
        let material = try sync.sealingMaterial(key: keys.dataKey, salt: sealed.writeSalt, info: info)
        let ciphertext = Data(sealed.ciphertext.dropFirst())
        try checkFramedChanges([Data("yank-sync/1/record-aad".utf8), Wire.integer(UInt64(1)), keys.accountID,
                                collection, id, sealed.writeSalt], error: .authenticationFailed) { aad in
            _ = try sync.crypto.gcmOpen(key: material.key, nonce: material.nonce, ciphertext: ciphertext, aad: aad)
        }
        try checkFramedChanges([Data("yank-sync/1/record".utf8), collection, id], error: .authenticationFailed) { info in
            let wrong = try sync.sealingMaterial(key: keys.dataKey, salt: sealed.writeSalt, info: info)
            _ = try sync.crypto.gcmOpen(key: wrong.key, nonce: wrong.nonce, ciphertext: ciphertext, aad: aad)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openRecord(SealedSyncRecord(writeSalt: changed(sealed.writeSalt), ciphertext: sealed.ciphertext),
                                 accountID: keys.accountID, dataKey: keys.dataKey, collection: .clips, recordID: id)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openRecord(sealed, accountID: changed(keys.accountID), dataKey: keys.dataKey,
                                 collection: .clips, recordID: id)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openRecord(sealed, accountID: keys.accountID, dataKey: keys.dataKey, collection: .snippets, recordID: id)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openRecord(sealed, accountID: keys.accountID, dataKey: keys.dataKey,
                                 collection: .clips, recordID: changed(id))
        }
    }

    @Test func pushBindsEveryFieldAndCutsAtCharacterBoundaries() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let keys = try sync.accountKeys(seed: Data(count: 20))
        let device = Data(repeating: 0x55, count: 16)
        let clipID = Data(repeating: 0x66, count: 16)
        let text = String(repeating: "\"👩🏽‍💻e\u{301}\n/", count: 500)
        let sealed = try sync.sealPushClip(text, clipID: clipID, expires: 3601, now: 1,
                                           accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        let opened = try sync.openPushClip(sealed, now: 1, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        #expect(sealed.count <= YankSync.pushPayloadLimit)
        #expect(opened.clipID == clipID)
        #expect(opened.expires == 3601)
        #expect(opened.id.count == 16)
        #expect(opened.text.count < text.count)
        #expect(String(text.prefix(opened.text.count)).utf8.elementsEqual(opened.text.utf8))
        #expect(try sync.pushJSON(String(text.prefix(opened.text.count + 1)), clipID: clipID,
                                  expires: 3601, id: opened.id) == sync.pushJSON(opened.text, clipID: clipID,
                                                                                expires: 3601, id: opened.id))
        let ascii = String(repeating: "a", count: 3000)
        let full = try sync.sealPushClip(ascii, clipID: clipID, expires: 3601, now: 1,
                                         accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        #expect(full.count == YankSync.pushPayloadLimit)
        let fullClip = try sync.openPushClip(full, now: 1, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        #expect(fullClip.text == String(ascii.prefix(fullClip.text.count)))

        let salt = Data(sealed.dropFirst().prefix(32))
        let ciphertext = Data(sealed.dropFirst(33))
        let info = try sync.pushInfo(deviceID: device)
        let aad = try sync.pushAAD(accountID: keys.accountID, deviceID: device, salt: salt)
        let material = try sync.sealingMaterial(key: keys.pushKey, salt: salt, info: info)
        try checkFramedChanges([Data("yank-sync/1/push-aad".utf8), keys.accountID, device, salt],
                               error: .authenticationFailed) { aad in
            _ = try sync.crypto.gcmOpen(key: material.key, nonce: material.nonce, ciphertext: ciphertext, aad: aad)
        }
        try checkFramedChanges([Data("yank-sync/1/push".utf8), device], error: .authenticationFailed) { info in
            let wrong = try sync.sealingMaterial(key: keys.pushKey, salt: salt, info: info)
            _ = try sync.crypto.gcmOpen(key: wrong.key, nonce: wrong.nonce, ciphertext: ciphertext, aad: aad)
        }

        #expect(throws: SyncError.authenticationFailed) {
            try sync.openPushClip(Data([1]) + changed(salt) + ciphertext, now: 1, accountID: keys.accountID,
                                   deviceID: device, pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openPushClip(sealed, now: 1, accountID: keys.accountID, deviceID: changed(device), pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.openPushClip(sealed, now: 1, accountID: changed(keys.accountID), deviceID: device, pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.invalidVersion) {
            try sync.openPushClip(changed(sealed), now: 1, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.expired) {
            try sync.openPushClip(sealed, now: 3601, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.invalidExpiry) {
            try sync.sealPushClip(text, clipID: clipID, expires: 86402, now: 1,
                                  accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        }
        #expect(throws: SyncError.payloadTooLarge) {
            try sync.openPushClip(Data(count: 2049), now: 1, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        }
    }
}
