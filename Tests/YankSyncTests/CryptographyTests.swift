// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct CryptographyTests {
    @Test func rfc5869Case1() throws {
        let crypto = try #require(TestBackend.primitives)
        let ikm = Data(repeating: 0x0b, count: 22)
        let salt = try hex("000102030405060708090a0b0c")
        let info = try hex("f0f1f2f3f4f5f6f7f8f9")
        let prk = try crypto.hkdfExtract(salt: salt, ikm: ikm)
        #expect(try prk == hex("077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"))
        let okm = try crypto.hkdfExpand(prk: prk, info: info, count: 42)
        #expect(try okm == hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"))
    }

    @Test func nistAES256GCM() throws {
        let crypto = try #require(TestBackend.primitives)
        let key = Data(count: 32)
        let nonce = Data(count: 12)
        let plaintext = Data(count: 16)
        let ciphertext = try hex("cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919")
        #expect(try crypto.gcmSeal(key: key, nonce: nonce, plaintext: plaintext, aad: Data()) == ciphertext)
        #expect(try crypto.gcmOpen(key: key, nonce: nonce, ciphertext: ciphertext, aad: Data()) == plaintext)
        #expect(throws: SyncError.authenticationFailed) {
            try crypto.gcmOpen(key: key, nonce: nonce, ciphertext: changed(ciphertext), aad: Data())
        }
        #expect(throws: SyncError.invalidLength) {
            try crypto.gcmSeal(key: Data(count: 16), nonce: nonce, plaintext: plaintext, aad: Data())
        }
        #expect(throws: SyncError.invalidLength) {
            try crypto.gcmOpen(key: key, nonce: Data(count: 11), ciphertext: ciphertext, aad: Data())
        }
    }

    @Test func rfc7748Section61() throws {
        let crypto = try #require(TestBackend.primitives)
        let alice = try hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
        let bob = try hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
        let alicePublic = try hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        let bobPublic = try hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
        let shared = try hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
        #expect(try crypto.x25519PublicKey(privateKey: alice) == alicePublic)
        #expect(try crypto.x25519PublicKey(privateKey: bob) == bobPublic)
        #expect(try crypto.x25519SharedSecret(privateKey: alice, publicKey: bobPublic) == shared)
        #expect(try crypto.x25519SharedSecret(privateKey: bob, publicKey: alicePublic) == shared)
        #expect(throws: SyncError.invalidPublicKey) {
            try crypto.x25519SharedSecret(privateKey: alice, publicKey: Data(count: 32))
        }
    }

    @Test func incrementalSHA256() throws {
        let crypto = try #require(TestBackend.primitives)
        let expected = try hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        var hash = try crypto.makeSHA256()
        try hash.update(Data("a".utf8))
        try hash.update(Data("bc".utf8))
        let digest = try hash.finalize()
        #expect(digest == expected)
        #expect(try crypto.sha256(Data("abc".utf8)) == expected)
    }

    @Test func rfc9180AuthenticatedVector() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let skE = try hex("805b278cabd22c9dbd461bf25771703eda4950ed3ef35b369163097899555356")
        let skR = try hex("47f1eee3670dfaaf27c30a83d06ee9f257af174727c17b35328ef730dfc1cd81")
        let pkR = try hex("3668d659cec6f338f4f8dc6da6733118d2a633f186a3c1415c895111a8eb7c7d")
        let skS = try hex("98fdf9b9773578a79d4ba82fbe483c74cc2e3b8d9525d148a18969fd79a74876")
        let pkS = try hex("4a91c3d0893433f5e31a79fc520f885527a1bc60bf2b0c72693dd7f0b2e41a5a")
        let info = try hex("4f6465206f6e2061204772656369616e2055726e")
        let aad = try hex("436f756e742d30")
        let plaintext = try hex("4265617574792069732074727574682c20747275746820626561757479")
        let enc = try hex("9e59f4b1fa5c876f684765290c34e51145894cc4f244342b9fb1a4bdfd8bb426")
        let shared = try hex("6579475ca739247fad60b7713b0077f1e966e0eaf6f95bff8fa41e446db4b226")
        let context = try hex("024ce5472ecdd5093ba0aecb8f871ff13f1fbc90ee76f0e18ace1a1b7e565bafa306f6ef962c9ee7cea40407b5d60f0f26990472faae3ac44c78366f1cac1ecde1")
        let secret = try hex("27b818ee96b7941c9741853455ae0df327739b575cd858167c0649548b47ef03")
        let key = try hex("db0218adcafe73ee2e320bd08146d232cedfbd45c7e43d1fae3f1c79dc179b40")
        let nonce = try hex("41da94323642095905a34938")
        let ciphertext = try hex("10b964283ac2cc0bdc4c85ab617291b446bf3832e9359b2c3a0facc50ea75a3c1afd08aeaacd6041d02eb560ec")

        let kem = try sync.authEncap(recipientPublicKey: pkR, senderPrivateKey: skS, ephemeralPrivateKey: skE)
        #expect(kem.enc == enc)
        #expect(kem.sharedSecret == shared)
        #expect(try sync.authDecap(enc: enc, recipientPrivateKey: skR, senderPublicKey: pkS) == shared)
        let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
        #expect(schedule.context == context)
        #expect(schedule.secret == secret)
        #expect(schedule.key == key)
        #expect(schedule.baseNonce == nonce)

        let sealed = try sync.hpkeSeal(plaintext, recipientPublicKey: pkR, senderPrivateKey: skS,
                                       info: info, aad: aad, ephemeralPrivateKey: skE)
        #expect(sealed == enc + ciphertext)
        #expect(try sync.hpkeOpen(sealed, recipientPrivateKey: skR, senderPublicKey: pkS,
                                  info: info, aad: aad) == plaintext)
        #expect(throws: SyncError.authenticationFailed) {
            try sync.hpkeOpen(sealed, recipientPrivateKey: skR, senderPublicKey: pkS, info: changed(info), aad: aad)
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.hpkeOpen(sealed, recipientPrivateKey: skR, senderPublicKey: pkS, info: info, aad: changed(aad))
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.hpkeOpen(changed(sealed), recipientPrivateKey: skR, senderPublicKey: pkS, info: info, aad: aad)
        }
    }
}
