// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import YankSync

func runPrimitiveVectors(using crypto: any SyncPrimitives) -> Bool {
    let groups: [(String, (any SyncPrimitives) throws -> Void)] = [
        ("sha256", checkSHA256),
        ("hkdf", checkHKDF),
        ("aes-gcm", checkGCM),
        ("x25519", checkX25519),
        ("random", checkRandom)
    ]
    var passed = true
    for (name, check) in groups {
        if !runGroup(name, { try check(crypto) }) { passed = false }
    }
    return passed
}

private func checkSHA256(_ crypto: any SyncPrimitives) throws {
    let abc = try fixtureHex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    let abd = try fixtureHex("a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9")
    let empty = try fixtureHex("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    try checkBytes("empty", expected: empty) { try crypto.sha256(Data()) }
    var hash = try crypto.makeSHA256()
    try hash.update(Data("ab".utf8))
    var fork = hash
    try hash.update(Data("c".utf8))
    try fork.update(Data("d".utf8))
    var beforeFinalize = hash
    try checkBytes("abc", expected: abc) { try hash.finalize() }
    try checkBytes("abcCopy", expected: abc) { try beforeFinalize.finalize() }
    try checkBytes("abd", expected: abd) { try fork.finalize() }
}

private func checkHKDF(_ crypto: any SyncPrimitives) throws {
    let input = Data(repeating: 0x0b, count: 22)
    let salt = Data(0x00...0x0c)
    let info = Data(0xf0...0xf9)
    let prk = try fixtureHex("077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
    let okm = try fixtureHex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    try checkBytes("RFC5869-A.1 extract", expected: prk) { try crypto.hkdfExtract(salt: salt, ikm: input) }
    try checkBytes("RFC5869-A.1 expand", expected: okm) {
        try crypto.hkdfExpand(prk: prk, info: info, count: okm.count)
    }
    let longPRK = try fixtureHex("06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244")
    let longOKM = try fixtureHex("b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87")
    try checkBytes("RFC5869-A.2 extract", expected: longPRK) {
        try crypto.hkdfExtract(salt: Data(0x60...0xaf), ikm: Data(0x00...0x4f))
    }
    try checkBytes("RFC5869-A.2 expand", expected: longOKM) {
        try crypto.hkdfExpand(prk: longPRK, info: Data(0xb0...0xff), count: longOKM.count)
    }
    let emptySaltPRK = try fixtureHex("19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04")
    let emptySaltOKM = try fixtureHex("8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    try checkBytes("RFC5869-A.3 extract", expected: emptySaltPRK) {
        try crypto.hkdfExtract(salt: Data(), ikm: input)
    }
    try checkBytes("RFC5869-A.3 expand", expected: emptySaltOKM) {
        try crypto.hkdfExpand(prk: emptySaltPRK, info: Data(), count: emptySaltOKM.count)
    }

    let maximumCount = 255 * prk.count
    let expectedDigest = try fixtureHex("06ce7419405a88a66ba5c9795579cb05130c85101924d187552a0f7f57deb091")
    let maximum = try crypto.hkdfExpand(prk: prk, info: info, count: maximumCount)
    try checkCount("maximumExpandLength", expected: maximumCount, actual: maximum.count)
    try checkBytes("maximumExpandSHA256", expected: expectedDigest) { try crypto.sha256(maximum) }
    try checkBytes("emptyExpand", expected: Data()) { try crypto.hkdfExpand(prk: prk, info: info, count: 0) }
    try expectError(.invalidLength, field: "overlongExpand") {
        _ = try crypto.hkdfExpand(prk: prk, info: info, count: maximumCount + 1)
    }
    try expectError(.invalidLength, field: "shortPRK") {
        _ = try crypto.hkdfExpand(prk: Data(), info: info, count: 0)
    }
}

private func checkGCM(_ crypto: any SyncPrimitives) throws {
    let key = try fixtureHex("feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308")
    let nonce = try fixtureHex("cafebabefacedbaddecaf888")
    let aad = try fixtureHex("feedfacedeadbeeffeedfacedeadbeefabaddad2")
    let text = try fixtureHex("d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39")
    let sealed = try fixtureHex("522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f66276fc6ece0f4e1768cddf8853bb2d551b")
    try checkGCMVector(crypto, name: "GCM", key: key, nonce: nonce, aad: aad, text: text, sealed: sealed)
    let emptyTag = try fixtureHex("530f8afbc74536b9a963b4f1c4cb738b")
    try checkGCMVector(crypto, name: "emptyGCM", key: Data(count: 32), nonce: Data(count: 12),
                       aad: Data(), text: Data(), sealed: emptyTag)
    try expectError(.invalidLength, field: "shortTag") {
        _ = try crypto.gcmOpen(key: key, nonce: nonce, ciphertext: Data(count: 15), aad: aad)
    }
    try expectError(.invalidLength, field: "shortNonce") {
        _ = try crypto.gcmSeal(key: key, nonce: Data(), plaintext: text, aad: aad)
    }
    try expectError(.invalidLength, field: "shortKey") {
        _ = try crypto.gcmSeal(key: Data(count: 16), nonce: nonce, plaintext: text, aad: aad)
    }
}

private func checkGCMVector(_ crypto: any SyncPrimitives, name: String, key: Data, nonce: Data, aad: Data,
                            text: Data, sealed: Data) throws {
    try checkBytes("\(name)Seal", expected: sealed) {
        try crypto.gcmSeal(key: key, nonce: nonce, plaintext: text, aad: aad)
    }
    try checkBytes("\(name)Open", expected: text) {
        try crypto.gcmOpen(key: key, nonce: nonce, ciphertext: sealed, aad: aad)
    }
    var wrongTag = sealed
    wrongTag[wrongTag.index(before: wrongTag.endIndex)] ^= 1
    try expectError(.authenticationFailed, field: "\(name)BadTag") {
        _ = try crypto.gcmOpen(key: key, nonce: nonce, ciphertext: wrongTag, aad: aad)
    }
}

private func checkX25519(_ crypto: any SyncPrimitives) throws {
    #if os(Windows)
    writeLine("x25519 provider \(try WindowsSyncPrimitives.x25519ProviderReport())")
    #endif
    let alice = try fixtureHex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    let bob = try fixtureHex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    let alicePublic = try fixtureHex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    let bobPublic = try fixtureHex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    let shared = try fixtureHex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
    try checkBytes("RFC7748-Alice public X", expected: alicePublic) { try crypto.x25519PublicKey(privateKey: alice) }
    try checkBytes("RFC7748-Bob public X", expected: bobPublic) { try crypto.x25519PublicKey(privateKey: bob) }
    try checkBytes("RFC7748-Alice agreed secret", expected: shared) {
        try crypto.x25519SharedSecret(privateKey: alice, publicKey: bobPublic)
    }
    try checkBytes("RFC7748-Bob agreed secret", expected: shared) {
        try crypto.x25519SharedSecret(privateKey: bob, publicKey: alicePublic)
    }
    var bobHigh = bobPublic
    bobHigh[bobHigh.index(before: bobHigh.endIndex)] |= 0x80
    try checkBytes("RFC7748-Bob high bit", expected: shared) {
        try crypto.x25519SharedSecret(privateKey: alice, publicKey: bobHigh)
    }
    let scalar = try fixtureHex("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4")
    let coordinate = try fixtureHex("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c")
    let agreement = try fixtureHex("c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552")
    try checkBytes("RFC7748-5.2 scalar multiplication", expected: agreement) {
        try crypto.x25519SharedSecret(privateKey: scalar, publicKey: coordinate)
    }
    try checkNoncanonicalCoordinates(crypto, scalar: alice)
    let lowOrderCoordinates = [
        "e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
        "5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"
    ]
    for (index, hex) in lowOrderCoordinates.enumerated() {
        let peer = try fixtureHex(hex)
        try expectError(.invalidPublicKey, field: "lowOrderPublicKey-\(index)") {
            _ = try crypto.x25519SharedSecret(privateKey: alice, publicKey: peer)
        }
    }
    try expectError(.invalidLength, field: "shortPublicKey") {
        _ = try crypto.x25519SharedSecret(privateKey: alice, publicKey: Data())
    }
    try expectError(.invalidLength, field: "shortPrivateKey") {
        _ = try crypto.x25519PublicKey(privateKey: Data())
    }
}

private func checkNoncanonicalCoordinates(_ crypto: any SyncPrimitives, scalar: Data) throws {
    let answers: [String?] = [
        nil,
        nil,
        "e80c0be9d3a1c5d71edd6316e8c9115ca35397cd47109bd38e32864f1adecf4d",
        "2b6282a3a5aa1380b79d8ed2f73811f182e35e17e25a86d23c4d2f65713a6b7f",
        "3dc4b23e14b1e04da492baeba54ae9cf9cd5298713903e6238e5128b31fa5e4e",
        "717efc3f25e74904ccdf9896b6eb5836e85a45b5a7a26f9e3acf91f0eb7d3f4a",
        "0fd3892bf714427086056b360e24a98cf0ee50ba6dc45744ebaa0bb8f9bc1f27",
        "af4f41d8794e87f83bef3bf7b0929d43133911c25c5105afb221a79fc9946c59",
        "c8f33c10fcf2b405bb6097703de0d4e706522736fae188e1ebf7e4c1bcc2211b",
        "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a",
        "01ee50445ed8b4ae530677b182359a0e41312b80ea4cc72185d18f352f485065",
        "e087cbdc36a1c45005481bc63b949590dcdc0f538a04c9bbc1c13e3db0b82a52",
        "98205c5722464a4fefa3535d51bb4bfd25e7f1584a4dd7afa74ce035d058892a",
        "b8042ba97fc573ca543f1d05a56f3dc45be0cb1b13cb9e01f07386e479980314",
        "53446a13586f563b6c32b9f40fa122a5f15af45c5e750003a27c280cd39bc340",
        "fd5168b75730fd82d6392d05d53e2346ccd2f0895d4588f68977be2bd719ba3b",
        "2fef9732a4204d308743ec3df457d9f6af7ab3601097e4201ff04d773ec4c815",
        "81a02a45014594332261085128959869fc0540c6b12380f51db4b41380de2c2c",
        "359668d79a67267a57ffef8f0f4a9882a7c0e3122cb1999c5626346383f9f811"
    ]
    for (offset, answer) in answers.enumerated() {
        var canonical = Data(count: 32)
        canonical[0] = UInt8(offset)
        var noncanonical = Data(repeating: 0xff, count: 32)
        noncanonical[0] = 0xed + UInt8(offset)
        noncanonical[31] = 0x7f
        var high = noncanonical
        high[31] |= 0x80
        let peers = [("canonical \(offset)", canonical), ("p+\(offset)", noncanonical), ("p+\(offset) high bit", high)]
        if let answer {
            let expected = try fixtureHex(answer)
            for (name, peer) in peers {
                try checkBytes(name, expected: expected) {
                    try crypto.x25519SharedSecret(privateKey: scalar, publicKey: peer)
                }
            }
        } else {
            for (name, peer) in peers {
                try expectError(.invalidPublicKey, field: name) {
                    _ = try crypto.x25519SharedSecret(privateKey: scalar, publicKey: peer)
                }
            }
        }
    }
}

private func checkRandom(_ crypto: any SyncPrimitives) throws {
    let first = try crypto.randomBytes(count: 32)
    let second = try crypto.randomBytes(count: 32)
    try checkCount("firstRandomLength", expected: 32, actual: first.count)
    try checkCount("secondRandomLength", expected: 32, actual: second.count)
    guard first.contains(where: { $0 != 0 }), second.contains(where: { $0 != 0 }), first != second else {
        throw VectorMismatch(field: "randomOutput", expected: "two distinct nonzero outputs", actual: "zero or repeated output")
    }
    try checkCount("emptyRandomLength", expected: 0, actual: crypto.randomBytes(count: 0).count)
    let privateKey = try crypto.x25519PrivateKey()
    try checkCount("privateKeyLength", expected: 32, actual: privateKey.count)
    guard privateKey.contains(where: { $0 != 0 }), privateKey != first, privateKey != second else {
        throw VectorMismatch(field: "randomPrivateKey", expected: "distinct nonzero private key", actual: "zero or repeated output")
    }
    try checkCount("publicKeyLength", expected: 32, actual: crypto.x25519PublicKey(privateKey: privateKey).count)
    try expectError(.invalidLength, field: "negativeRandomLength") {
        _ = try crypto.randomBytes(count: -1)
    }
}
