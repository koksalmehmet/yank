// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
import Foundation
import Testing
@testable import YankSync

@Test func cryptoKitAuthenticatedHPKEInteroperates() throws {
    let sync = YankSync(primitives: AppleSyncPrimitives())
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let sender = Curve25519.KeyAgreement.PrivateKey()
    let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
    let info = Data("Yank HPKE info".utf8)
    let aad = Data("Yank HPKE aad".utf8)
    let plaintext = Data("Yank HPKE plaintext".utf8)

    let ours = try sync.hpkeSeal(plaintext, recipientPublicKey: recipient.publicKey.rawRepresentation,
                                senderPrivateKey: sender.rawRepresentation, info: info, aad: aad)
    var appleRecipient = try HPKE.Recipient(privateKey: recipient, ciphersuite: suite, info: info,
                                            encapsulatedKey: Data(ours.prefix(32)), authenticatedBy: sender.publicKey)
    #expect(try appleRecipient.open(Data(ours.dropFirst(32)), authenticating: aad) == plaintext)

    var appleSender = try HPKE.Sender(recipientKey: recipient.publicKey, ciphersuite: suite, info: info,
                                      authenticatedBy: sender)
    let apple = try appleSender.encapsulatedKey + appleSender.seal(plaintext, authenticating: aad)
    #expect(try sync.hpkeOpen(apple, recipientPrivateKey: recipient.rawRepresentation,
                             senderPublicKey: sender.publicKey.rawRepresentation, info: info, aad: aad) == plaintext)
}
#endif
