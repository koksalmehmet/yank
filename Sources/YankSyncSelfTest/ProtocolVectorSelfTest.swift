// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
@_spi(SelfTest) import YankSync

func runProtocolVectors(at path: String, using crypto: any SyncPrimitives) -> Bool {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        writeLine("vectors fail unreadable: \(error)")
        return false
    }
    let fixtures: [String: [String: String]]
    do {
        fixtures = try JSONDecoder().decode([String: [String: String]].self, from: data)
    } catch {
        writeLine("vectors fail json: \(error)")
        return false
    }
    let names = ["account", "pairing", "pairing_pq", "pairing_pq_classical", "pairing_pq_reject", "inbox_pq",
                 "hpke", "record", "file", "push", "authority", "dpop",
                 "library_pin", "library_rotation", "library_key", "library_activation", "library_meta", "library_snippet"]
    guard Set(fixtures.keys) == Set(names) else {
        writeLine("vectors fail sections")
        return false
    }
    let sync = YankSync(primitives: crypto)
    let account = fixtures["account", default: [:]]
    let pairing = fixtures["pairing", default: [:]]
    let hpke = fixtures["hpke", default: [:]]
    let record = fixtures["record", default: [:]]
    let groups: [(String, () throws -> Void)] = [
        ("account", { try checkAccount(Section(account), sync: sync, crypto: crypto) }),
        ("pairing", { try checkPairing(Section(pairing), sync: sync, crypto: crypto, account: account, hpke: hpke) }),
        ("pairing_pq", { try checkPairingPQ(Section(fixtures["pairing_pq", default: [:]]), sync: sync, crypto: crypto, account: account, pairing: pairing, hpke: hpke) }),
        ("pairing_pq_classical", { try checkPairingPQClassical(Section(fixtures["pairing_pq_classical", default: [:]]), sync: sync, crypto: crypto, account: account, pairing: pairing, pq: fixtures["pairing_pq", default: [:]], hpke: hpke) }),
        ("pairing_pq_reject", { try checkPairingPQReject(Section(fixtures["pairing_pq_reject", default: [:]]), sync: sync, crypto: crypto, pairing: pairing, pq: fixtures["pairing_pq", default: [:]], hpke: hpke) }),
        ("inbox_pq", { try checkInboxPQ(Section(fixtures["inbox_pq", default: [:]]), sync: sync, crypto: crypto, account: account) }),
        ("hpke", { try checkHPKE(Section(hpke), sync: sync, crypto: crypto, account: account, pairing: pairing) }),
        ("record", { try checkRecord(Section(record), sync: sync, crypto: crypto, account: account) }),
        ("file", { try checkFile(Section(fixtures["file", default: [:]]), sync: sync, crypto: crypto) }),
        ("push", { try checkPush(Section(fixtures["push", default: [:]]), sync: sync, crypto: crypto, account: account, record: record) }),
        ("authority", { try checkAuthority(Section(fixtures["authority", default: [:]]), sync: sync, crypto: crypto) }),
        ("dpop", { try checkDPoP(Section(fixtures["dpop", default: [:]]), sync: sync, crypto: crypto) }),
        ("library_format_2", {
            let owner = try sync.accountKeys(seed: requiredHex(account, "seed"))
            try checkLibraryVectors(fixtures, sync: sync, crypto: crypto, owner: owner)
        })
    ]
    var passed = true
    for (name, check) in groups {
        if !runGroup(name, check) { passed = false }
    }
    return passed
}

struct VectorMismatch: Error {
    let field: String
    let expected: String
    let actual: String
}

private final class Section {
    private var fields: [String: String]

    init(_ fields: [String: String]) {
        self.fields = fields
    }

    func text(_ name: String) throws -> String {
        guard let value = fields.removeValue(forKey: name) else {
            throw VectorMismatch(field: name, expected: "present", actual: "missing")
        }
        return value
    }

    func bytes(_ name: String) throws -> Data {
        let source = try text(name)
        return try fixtureHex(source, field: name)
    }

    func number(_ name: String) throws -> UInt64 {
        let value = try bytes(name)
        guard value.count == 8 else {
            throw VectorMismatch(field: name, expected: "0000000000000000", actual: Wire.hex(value))
        }
        return Wire.readInteger(value, as: UInt64.self)
    }

    func check(_ name: String, _ actual: Data) throws {
        try checkBytes(name, expected: bytes(name), actual: actual)
    }

    func check(_ name: String, _ actual: String) throws {
        let expected = try text(name)
        try checkBytes(name, expected: Data(expected.utf8), actual: Data(actual.utf8))
    }

    func check(_ name: String, _ actual: UInt64) throws {
        let expected = try number(name)
        guard actual == expected else {
            throw VectorMismatch(field: name, expected: Wire.hex(Wire.integer(expected)), actual: Wire.hex(Wire.integer(actual)))
        }
    }

    func finish() throws {
        guard fields.isEmpty else {
            throw VectorMismatch(field: "unchecked " + fields.keys.sorted().joined(separator: ","), expected: "", actual: "")
        }
    }
}

private func checkAccount(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives) throws {
    let seed = try vector.bytes("seed")
    try vector.check("seedSalt", Data("yank-sync/1/seed".utf8))
    try vector.check("seedPRK", sync.seedPRK(seed))
    for (field, label) in [
        ("accountIDInfo", "account-id"), ("accessKeyInfo", "access-key"),
        ("dataKeyInfo", "data-key"), ("pushKeyInfo", "push-key")
    ] {
        try vector.check(field, Wire.labeled(label))
    }
    let keys = try sync.accountKeys(seed: seed)
    let accessKey = try sync.accessKey(seed: seed)
    try vector.check("accountID", keys.accountID)
    try vector.check("accessKey", accessKey)
    try vector.check("accessKeySHA256", crypto.sha256(accessKey))
    try vector.check("dataKey", keys.dataKey)
    try vector.check("pushKey", keys.pushKey)
    try vector.check("accountHeader", keys.accountHeader)
    try vector.check("authorizationHeader", "Bearer " + Wire.base64URL(accessKey))
    let check = try Wire.labeled("recovery-check", seed)
    try vector.check("recoveryCheckInput", check)
    try vector.check("recoveryCheckSHA256", crypto.sha256(check))
    let recovery = try sync.recoveryKey(seed: seed)
    try vector.check("recoveryKey", recovery)
    let recovered = try sync.readRecoveryKey(recovery)
    guard recovered == seed else {
        throw VectorMismatch(field: "readRecoveryKey", expected: Wire.hex(seed), actual: Wire.hex(recovered))
    }
    try vector.finish()
}

private func checkPairing(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, account: [String: String], hpke: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let address = try SyncServerAddress(vector.text("serverAddress"))
    try vector.check("serverAddressBytes", address.bytes)
    let skS = try vector.bytes("senderPrivateKey")
    let skR = try vector.bytes("recipientPrivateKey")
    let skE = try requiredHex(hpke, "ephemeralPrivateKey")
    let random = try vector.bytes("random")
    let capability = try vector.bytes("capability")
    guard capability.count == 1 else {
        throw VectorMismatch(field: "capability", expected: "00", actual: Wire.hex(capability))
    }
    let offer = try sync.makePairingOffer(address: address, now: vector.number("offerTime"), privateKey: skS,
                                          random: random, capability: capability[0])
    try vector.check("offerExpiry", offer.expires)
    try vector.check("senderPublicKey", offer.publicKey)
    let commitInput = try Wire.labeled("pairing-commit", offer.publicKey, random, capability)
    try vector.check("commitInput", commitInput)
    try vector.check("commitSHA256", crypto.sha256(commitInput))
    try vector.check("commitment", offer.commitment)
    let pairingCheck = try Wire.labeled("pairing-check", offer.commitment, capability)
    try vector.check("pairingCheckInput", pairingCheck)
    try vector.check("pairingCheckSHA256", crypto.sha256(pairingCheck))
    try vector.check("pairingCode", offer.code)
    try vector.check("pairingSalt", Data("yank-sync/1/pairing".utf8))
    try vector.check("pairingPRK", sync.pairingPRK(offer.commitment))
    try vector.check("pairingIDInfo", Wire.labeled("pairing-id"))
    try vector.check("requestKeyInfo", Wire.labeled("pairing-request-key"))
    try vector.check("responseKeyInfo", Wire.labeled("pairing-response-key"))
    try vector.check("pairingID", offer.pairingID)
    try vector.check("requestKey", offer.keys.request)
    try vector.check("responseKey", offer.keys.response)

    let requestNonce = try vector.bytes("requestNonce")
    let request = try sync.makePairingRequest(commitment: sync.readPairingCode(offer.code), address: address,
                                              now: vector.number("requestTime"), privateKey: skR, nonce: requestNonce,
                                              capability: capability[0])
    try vector.check("requestExpiry", request.expires)
    let pkR = request.publicKey
    try vector.check("recipientPublicKey", pkR)
    let requestAAD = try Wire.labeled("pairing-request", offer.pairingID, address.bytes)
    try vector.check("requestAAD", requestAAD)
    try vector.check("requestCiphertext", Data(request.message.dropFirst(1 + requestNonce.count)))
    try vector.check("request", request.message)
    try vector.check("requestSHA256", request.requestHash)
    let confirmInput = try Wire.labeled("pairing-confirm", offer.pairingID, address.bytes, pkR)
    let confirmBits = try sync.confirmationBits(pairingID: offer.pairingID, address: address, publicKey: pkR)
    let confirmCheck = try Wire.labeled("confirm-check", confirmBits)
    try vector.check("confirmationInput", confirmInput)
    try vector.check("confirmationSHA256", crypto.sha256(confirmInput))
    try vector.check("confirmationBits", confirmBits)
    try vector.check("confirmationCheckInput", confirmCheck)
    try vector.check("confirmationCheckSHA256", crypto.sha256(confirmCheck))
    try vector.check("confirmation", request.confirmation)

    let now = try vector.number("approvalTime")
    let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation, offer: offer, now: now)
    guard approval.requestHash == request.requestHash else {
        throw VectorMismatch(field: "approvalHash", expected: Wire.hex(request.requestHash), actual: Wire.hex(approval.requestHash))
    }
    let responseNonce = try vector.bytes("responseNonce")
    let response = try sync.makePairingResponse(seed: seed, approval: approval, now: now, nonce: responseNonce,
                                                ephemeralPrivateKey: skE)
    let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, pkR, request.requestHash)
    let responsePlain = try sync.openPairingEnvelope(response, key: offer.keys.response, aad: responseAAD)
    try vector.check("responseAAD", responseAAD)
    try vector.check("responsePlaintext", responsePlain)
    try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
    try vector.check("response", response)
    let opened = try sync.openPairingResponse(response, request: request, now: vector.number("openTime"))
    guard opened == seed else {
        throw VectorMismatch(field: "openedSeed", expected: Wire.hex(seed), actual: Wire.hex(opened))
    }
    try vector.finish()
}

private func checkHPKE(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, account: [String: String], pairing: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let skS = try requiredHex(pairing, "senderPrivateKey")
    let skR = try requiredHex(pairing, "recipientPrivateKey")
    let pkR = try requiredHex(pairing, "recipientPublicKey")
    let pkS = try requiredHex(pairing, "senderPublicKey")
    let pairingID = try requiredHex(pairing, "pairingID")
    let addressBytes = try requiredHex(pairing, "serverAddressBytes")
    let requestHash = try requiredHex(pairing, "requestSHA256")
    let expiry = try requiredNumber(pairing, "offerExpiry")
    let skE = try vector.bytes("ephemeralPrivateKey")
    let kemSuite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
    let hpkeSuite = Data("HPKE".utf8) + Wire.integer(UInt16(0x0020)) + Wire.integer(UInt16(0x0001)) + Wire.integer(UInt16(0x0002))
    try vector.check("kemSuiteID", kemSuite)
    try vector.check("hpkeSuiteID", hpkeSuite)
    let kem = try sync.authEncap(recipientPublicKey: pkR, senderPrivateKey: skS, ephemeralPrivateKey: skE)
    let dhE = try crypto.x25519SharedSecret(privateKey: skE, publicKey: pkR)
    let dhS = try crypto.x25519SharedSecret(privateKey: skS, publicKey: pkR)
    try vector.check("enc", kem.enc)
    try vector.check("ephemeralDH", dhE)
    try vector.check("senderDH", dhS)
    try vector.check("kemContext", kem.enc + pkR + pkS)
    try vector.check("eaePRK", sync.labeledExtract(suite: kemSuite, label: "eae_prk", ikm: dhE + dhS))
    try vector.check("sharedSecret", kem.sharedSecret)
    let info = try Wire.labeled("pairing-seed", pairingID, addressBytes, pkR, pkS, requestHash)
    let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
    try vector.check("info", info)
    try vector.check("aad", Data())
    try vector.check("mode", Data(schedule.context.prefix(1)))
    try vector.check("pskIDHash", Data(schedule.context.dropFirst().prefix(32)))
    try vector.check("infoHash", Data(schedule.context.suffix(32)))
    try vector.check("keyScheduleContext", schedule.context)
    try vector.check("secret", schedule.secret)
    try vector.check("key", schedule.key)
    try vector.check("baseNonce", schedule.baseNonce)
    let plaintext = try Wire.frame([seed, Wire.integer(expiry)])
    let sealed = try sync.hpkeSeal(plaintext, recipientPublicKey: pkR, senderPrivateKey: skS, info: info, aad: Data(),
                                  ephemeralPrivateKey: skE)
    try vector.check("plaintext", plaintext)
    try vector.check("ciphertext", Data(sealed.dropFirst(kem.enc.count)))
    try vector.check("sealed", sealed)
    let opened = try sync.hpkeOpen(sealed, recipientPrivateKey: skR, senderPublicKey: pkS, info: info, aad: Data())
    guard opened == plaintext else {
        throw VectorMismatch(field: "openedPlaintext", expected: Wire.hex(plaintext), actual: Wire.hex(opened))
    }
    try vector.finish()
    try checkPublishedHPKE(sync)
}

private func checkRecord(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, account: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let keys = try sync.accountKeys(seed: seed)
    let id = try vector.bytes("id")
    let salt = try vector.bytes("writeSalt")
    let json = try Data(vector.text("json").utf8)
    guard let collection = RecordCollection(rawValue: try vector.text("collection")) else {
        throw VectorMismatch(field: "collection", expected: "clips", actual: "invalid")
    }
    let info = try sync.recordInfo(collection: collection, recordID: id)
    try vector.check("fixedRecordID", YankSync.fixedRecordID)
    try vector.check("info", info)
    let aad = try sync.recordAAD(accountID: keys.accountID, collection: collection, recordID: id, writeSalt: salt)
    try vector.check("aad", aad)
    let material = try checkMaterial(vector, sync: sync, crypto: crypto, key: keys.dataKey, salt: salt, info: info)
    let padded = try YankSync.padRecord(json)
    try vector.check("jsonLengthPrefix", Data(padded.prefix(4)))
    try vector.check("padded", padded)
    let sealed = try sync.sealRecord(json, accountID: keys.accountID, dataKey: keys.dataKey, collection: collection,
                                     recordID: id, writeSalt: salt)
    try vector.check("ciphertext", sealed.ciphertext)
    let opened = try sync.openRecord(sealed, accountID: keys.accountID, dataKey: keys.dataKey, collection: collection, recordID: id)
    guard opened == json else {
        throw VectorMismatch(field: "openedJSON", expected: Wire.hex(json), actual: Wire.hex(opened))
    }
    try vector.finish()
    var tampered = sealed.ciphertext
    tampered[tampered.index(before: tampered.endIndex)] ^= 1
    try expectError(.authenticationFailed, field: "tamperedTag") {
        _ = try crypto.gcmOpen(key: material.key, nonce: material.nonce, ciphertext: Data(tampered.dropFirst()), aad: aad)
    }
}

private func checkFile(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives) throws {
    let length = try vector.number("length")
    let modulo = try vector.number("patternModulo")
    guard length == 2 * 1_048_576 + 5 else {
        throw VectorMismatch(field: "length", expected: Wire.hex(Wire.integer(UInt64(2 * 1_048_576 + 5))),
                             actual: Wire.hex(Wire.integer(length)))
    }
    guard modulo == 251 else {
        throw VectorMismatch(field: "patternModulo", expected: Wire.hex(Wire.integer(UInt64(251))),
                             actual: Wire.hex(Wire.integer(modulo)))
    }
    let chunkSize = YankSync.fileChunkSize
    try vector.check("chunkSize", UInt64(chunkSize))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("yank-sync-selftest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try updatingHandle(root.appendingPathComponent("source"))
    let stored = try updatingHandle(root.appendingPathComponent("stored"))
    let openedFile = try updatingHandle(root.appendingPathComponent("opened"))
    defer {
        try? source.close()
        try? stored.close()
        try? openedFile.close()
    }
    for offset in stride(from: 0, to: Int(length), by: chunkSize) {
        let bytes = Data((offset..<min(offset + chunkSize, Int(length))).map { UInt8($0 % Int(modulo)) })
        try source.write(contentsOf: bytes)
    }
    try source.seek(toOffset: 0)
    let id = try vector.bytes("id")
    try vector.check("aad", sync.fileAAD(id))
    let key = try vector.bytes("key")
    let descriptor = try sync.sealFile(from: source, to: stored, fileID: id, fileKey: key)
    guard descriptor.length == length else {
        throw VectorMismatch(field: "descriptorLength", expected: Wire.hex(Wire.integer(length)),
                             actual: Wire.hex(Wire.integer(descriptor.length)))
    }
    try vector.check("chunks", descriptor.chunks)
    try vector.check("sha256", descriptor.sha256)
    for index in 0..<descriptor.chunks {
        try vector.check("chunk\(index)Nonce", sync.fileNonce(index: index, final: index == descriptor.chunks - 1))
    }
    try vector.check("storedLength", stored.offset())
    try stored.seek(toOffset: 0)
    try vector.check("storedSHA256", hash(stored, using: crypto))
    try stored.seek(toOffset: 0)
    try sync.openFile(from: stored, to: openedFile, descriptor: descriptor)
    let openedLength = try openedFile.offset()
    guard openedLength == length else {
        throw VectorMismatch(field: "openedLength", expected: Wire.hex(Wire.integer(length)),
                             actual: Wire.hex(Wire.integer(openedLength)))
    }
    try openedFile.seek(toOffset: 0)
    let openedHash = try hash(openedFile, using: crypto)
    guard openedHash == descriptor.sha256 else {
        throw VectorMismatch(field: "openedSHA256", expected: Wire.hex(descriptor.sha256), actual: Wire.hex(openedHash))
    }
    try vector.finish()
    try checkEmptyFile(sync, root: root, id: id, key: key)
}

private func checkPush(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, account: [String: String], record: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let keys = try sync.accountKeys(seed: seed)
    let recordID = try requiredHex(record, "id")
    let device = try vector.bytes("deviceID")
    let id = try vector.bytes("id")
    let salt = try vector.bytes("salt")
    let text = try vector.text("text")
    let now = try vector.number("now")
    let expires = try vector.number("expires")
    try vector.check("clipID", recordID)
    let info = try sync.pushInfo(deviceID: device)
    try vector.check("info", info)
    try vector.check("aad", sync.pushAAD(accountID: keys.accountID, deviceID: device, salt: salt))
    try checkMaterial(vector, sync: sync, crypto: crypto, key: keys.pushKey, salt: salt, info: info)
    let json = try sync.pushJSON(text, clipID: recordID, expires: expires, id: id)
    try checkBytes("json", expected: Data(vector.text("json").utf8), actual: json)
    let payload = try sync.sealPushClip(text, clipID: recordID, expires: expires, now: now, accountID: keys.accountID,
                                        deviceID: device, pushKey: keys.pushKey, id: id, salt: salt)
    try vector.check("payload", payload)
    let opened = try sync.openPushClip(payload, now: now, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
    guard opened.id == id else {
        throw VectorMismatch(field: "openedID", expected: Wire.hex(id), actual: Wire.hex(opened.id))
    }
    guard opened.clipID == recordID else {
        throw VectorMismatch(field: "openedClipID", expected: Wire.hex(recordID), actual: Wire.hex(opened.clipID))
    }
    try checkBytes("openedText", expected: Data(text.utf8), actual: Data(opened.text.utf8))
    guard opened.expires == expires else {
        throw VectorMismatch(field: "openedExpires", expected: Wire.hex(Wire.integer(expires)), actual: Wire.hex(Wire.integer(opened.expires)))
    }
    try vector.finish()
}

private func checkAuthority(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives) throws {
    let seed = try vector.bytes("seed")
    try vector.check("seedPRK", sync.seedPRK(seed))
    try vector.check("authorityKeyInfo", Wire.labeled("authority-key"))
    let keys = try sync.accountKeys(seed: seed)
    try vector.check("authorityKey", keys.authorityKey)
    try vector.check("authorityPublicKey", crypto.x25519PublicKey(privateKey: keys.authorityKey))
    let serverPrivate = try vector.bytes("serverPrivateKey")
    let serverPublic = try crypto.x25519PublicKey(privateKey: serverPrivate)
    try vector.check("serverKey", serverPublic)
    let challengeID = try vector.bytes("challengeID")
    try vector.check("accountID", keys.accountID)
    let thumbprint = try vector.bytes("jkt")
    let address = try SyncServerAddress("https://sync.example")
    try vector.check("serverAddressBytes", address.bytes)
    let shared = try crypto.x25519SharedSecret(privateKey: keys.authorityKey, publicKey: serverPublic)
    try vector.check("shared", shared)
    let salt = Data("yank-sync/1/authority-proof".utf8)
    try vector.check("proofSalt", salt)
    let proofPRK = try crypto.hkdfExtract(salt: salt, ikm: shared)
    try vector.check("proofPRK", proofPRK)
    let proofKeyInfo = try Wire.labeled("authority-proof-key")
    try vector.check("proofKeyInfo", proofKeyInfo)
    let proofKey = try crypto.hkdfExpand(prk: proofPRK, info: proofKeyInfo, count: keys.authorityKey.count)
    try vector.check("proofKey", proofKey)
    let proofInput = try Wire.labeled("authority-proof", keys.accountID, challengeID, thumbprint, address.bytes)
    try vector.check("proofInput", proofInput)
    let proof = try sync.hmacSHA256(key: proofKey, message: proofInput)
    try vector.check("proof", proof)
    let produced = try sync.authorityProof(authorityKey: keys.authorityKey, serverPublicKey: serverPublic,
                                           accountID: keys.accountID, challengeID: challengeID, thumbprint: thumbprint,
                                           serverAddress: address.bytes)
    guard produced == proof else {
        throw VectorMismatch(field: "authorityProof", expected: Wire.hex(proof), actual: Wire.hex(produced))
    }
    try vector.finish()
}

private func checkDPoP(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives) throws {
    let privateKey = try vector.bytes("privateKey")
    let x = try vector.bytes("x")
    let y = try vector.bytes("y")
    let jwk = try SyncDPoP.jwkJSON(x: x, y: y)
    guard privateKey.count == x.count else {
        throw VectorMismatch(field: "privateKey", expected: String(x.count), actual: String(privateKey.count))
    }
    try vector.check("jwk", jwk)
    try vector.check("jktInput", jwk)
    let thumbprint = try crypto.sha256(Data(jwk.utf8))
    try vector.check("jkt", thumbprint)
    try vector.check("jktBase64URL", Wire.base64URL(thumbprint))
    let token = try vector.text("accessToken")
    try vector.check("ath", sync.accessTokenAth(token))
    let address = try SyncServerAddress("https://sync.example")
    let htu = address.text + "/v1/changes"
    try vector.check("htu", htu)
    let header = try vector.text("header")
    let payload = try vector.text("payload")
    let signingInput = Wire.base64URL(Data(header.utf8)) + "." + Wire.base64URL(Data(payload.utf8))
    try vector.check("signingInput", signingInput)
    let signature = try vector.bytes("signature")
    guard signature.count == 64 else {
        throw VectorMismatch(field: "signature", expected: "64", actual: String(signature.count))
    }
    try vector.check("proof", signingInput + "." + Wire.base64URL(signature))
    #if canImport(CryptoKit)
    let key = try SoftwareSyncDeviceKey(rawRepresentation: privateKey)
    guard key.x == x, key.y == y else {
        throw VectorMismatch(field: "publicKey", expected: Wire.hex(x + y), actual: Wire.hex(key.x + key.y))
    }
    let message = Data(signingInput.utf8)
    guard SoftwareSyncDeviceKey.verify(signature: signature, message: message, x: x, y: y) else {
        throw VectorMismatch(field: "signature", expected: Wire.hex(signature), actual: "rejected")
    }
    struct FixedPayload: Decodable { let iat: UInt64; let jti: String }
    let fixed = try JSONDecoder().decode(FixedPayload.self, from: Data(payload.utf8))
    guard let jti = Wire.readBase64URL(fixed.jti, count: 16) else {
        throw VectorMismatch(field: "jti", expected: "16", actual: fixed.jti)
    }
    let minted = try SyncDPoP.proof(key: key, sync: sync, method: "GET", htu: htu, iat: fixed.iat, jti: jti,
                                    accessToken: token, nonce: nil)
    let parts = minted.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, let mintedSignature = Wire.readBase64URL(String(parts[2]), count: 64) else {
        throw VectorMismatch(field: "mintedProof", expected: "compact", actual: minted)
    }
    let mintedInput = String(parts[0]) + "." + String(parts[1])
    guard SoftwareSyncDeviceKey.verify(signature: mintedSignature, message: Data(mintedInput.utf8), x: x, y: y) else {
        throw VectorMismatch(field: "mintedProof", expected: "valid", actual: "rejected")
    }
    #endif
    try vector.finish()
}

@discardableResult
private func checkMaterial(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, key: Data, salt: Data, info: Data) throws -> (key: Data, nonce: Data) {
    let prk = try crypto.hkdfExtract(salt: salt, ikm: key)
    try vector.check("prk", prk)
    let material = try sync.sealingMaterial(key: key, salt: salt, info: info)
    try vector.check("okm", material.key + material.nonce)
    try vector.check("key", material.key)
    try vector.check("nonce", material.nonce)
    return material
}

private func hash(_ file: FileHandle, using crypto: any SyncPrimitives) throws -> Data {
    var hash = try crypto.makeSHA256()
    while let bytes = try file.read(upToCount: 65536), !bytes.isEmpty {
        try hash.update(bytes)
    }
    return try hash.finalize()
}

private func updatingHandle(_ url: URL) throws -> FileHandle {
    try Data().write(to: url)
    return try FileHandle(forUpdating: url)
}

private func checkPairingPQ(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives,
                            account: [String: String], pairing: [String: String], hpke: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let address = try SyncServerAddress(requiredText(pairing, "serverAddress"))
    let skS = try requiredHex(pairing, "senderPrivateKey")
    let skR = try requiredHex(pairing, "recipientPrivateKey")
    let random = try requiredHex(pairing, "random")
    let capability = try vector.bytes("capability")
    guard capability.count == 1, capability[0] == 1 else {
        throw VectorMismatch(field: "capability", expected: "01", actual: Wire.hex(capability))
    }
    let offer = try sync.makePairingOffer(address: address, now: requiredNumber(pairing, "offerTime"), privateKey: skS,
                                          random: random, capability: capability[0])
    let senderPublic = try requiredHex(pairing, "senderPublicKey")
    guard offer.publicKey == senderPublic else {
        throw VectorMismatch(field: "senderPublicKey", expected: Wire.hex(senderPublic), actual: Wire.hex(offer.publicKey))
    }
    let offerExpiry = try requiredNumber(pairing, "offerExpiry")
    guard offer.expires == offerExpiry else {
        throw VectorMismatch(field: "offerExpiry", expected: Wire.hex(Wire.integer(offerExpiry)),
                             actual: Wire.hex(Wire.integer(offer.expires)))
    }
    let commitInput = try Wire.labeled("pairing-commit", offer.publicKey, random, capability)
    try vector.check("commitInput", commitInput)
    try vector.check("commitSHA256", crypto.sha256(commitInput))
    try vector.check("commitment", offer.commitment)
    let pairingCheck = try Wire.labeled("pairing-check", offer.commitment, capability)
    try vector.check("pairingCheckInput", pairingCheck)
    try vector.check("pairingCheckSHA256", crypto.sha256(pairingCheck))
    try vector.check("pairingCode", offer.code)
    let rawCode = offer.code.replacingOccurrences(of: "-", with: "")
    guard rawCode.count == 25, rawCode[rawCode.index(rawCode.startIndex, offsetBy: 20)] == "1" else {
        throw VectorMismatch(field: "pairingCode", expected: "25 with capability 1", actual: rawCode)
    }
    guard try sync.readPairingCode(offer.code) == offer.commitment else {
        throw VectorMismatch(field: "readPairingCode", expected: Wire.hex(offer.commitment), actual: "rejected")
    }
    try vector.check("pairingPRK", sync.pairingPRK(offer.commitment))
    try vector.check("pairingID", offer.pairingID)
    try vector.check("requestKey", offer.keys.request)
    try vector.check("responseKey", offer.keys.response)

    let mlkemSeed = try vector.bytes("mlkemSeed")
    let mlkemPublic = try sync.mlkemPublicKey(seed: mlkemSeed)
    try vector.check("mlkemPublicKey", mlkemPublic)
    let mlkemRandom = try vector.bytes("mlkemRandom")
    guard mlkemRandom.count == 32 else {
        throw VectorMismatch(field: "mlkemRandom", expected: "32", actual: String(mlkemRandom.count))
    }
    let mlkemCiphertext = try vector.bytes("mlkemCiphertext")
    let mlkemShared = try sync.mlkemDecapsulate(seed: mlkemSeed, ciphertext: mlkemCiphertext)
    try vector.check("mlkemShared", mlkemShared)

    let requestNonce = try requiredHex(pairing, "requestNonce")
    let request = try sync.makePairingRequest(commitment: offer.commitment, address: address,
                                              now: requiredNumber(pairing, "requestTime"), privateKey: skR,
                                              nonce: requestNonce, capability: capability[0], mlkemSeed: mlkemSeed)
    let recipientPublic = try requiredHex(pairing, "recipientPublicKey")
    guard request.publicKey == recipientPublic else {
        throw VectorMismatch(field: "recipientPublicKey", expected: Wire.hex(recipientPublic),
                             actual: Wire.hex(request.publicKey))
    }
    guard request.mlkemPublicKey == mlkemPublic else {
        throw VectorMismatch(field: "mlkemPublicKey", expected: Wire.hex(mlkemPublic), actual: Wire.hex(request.mlkemPublicKey))
    }
    let requestPlaintext = try Wire.frame([request.publicKey, mlkemPublic])
    try vector.check("requestPlaintext", requestPlaintext)
    let requestAAD = try Wire.labeled("pairing-request-pq", offer.pairingID, address.bytes)
    try vector.check("requestAAD", requestAAD)
    try vector.check("requestCiphertext", Data(request.message.dropFirst(1 + requestNonce.count)))
    try vector.check("request", request.message)
    try vector.check("requestSHA256", request.requestHash)
    let confirmInput = try Wire.labeled("pairing-confirm-pq", offer.pairingID, address.bytes, request.publicKey, mlkemPublic)
    try vector.check("confirmationInput", confirmInput)
    try vector.check("confirmationSHA256", crypto.sha256(confirmInput))
    let confirmBits = try sync.confirmationBits(pairingID: offer.pairingID, address: address,
                                                publicKey: request.publicKey, mlkemPublicKey: mlkemPublic)
    try vector.check("confirmationBits", confirmBits)
    let confirmCheck = try Wire.labeled("confirm-check", confirmBits)
    try vector.check("confirmationCheckInput", confirmCheck)
    try vector.check("confirmationCheckSHA256", crypto.sha256(confirmCheck))
    try vector.check("confirmation", request.confirmation)
    let approvalTime = try requiredNumber(pairing, "approvalTime")
    let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation,
                                                  offer: offer, now: approvalTime)
    guard approval.requestHash == request.requestHash else {
        throw VectorMismatch(field: "approvalHash", expected: Wire.hex(request.requestHash), actual: Wire.hex(approval.requestHash))
    }

    let publishedEphemeral = try requiredHex(hpke, "ephemeralPrivateKey")
    let skE = try vector.bytes("ephemeralPrivateKey")
    guard skE == publishedEphemeral else {
        throw VectorMismatch(field: "ephemeralPrivateKey", expected: Wire.hex(publishedEphemeral), actual: Wire.hex(skE))
    }
    let pkR = request.publicKey
    let pkS = offer.publicKey
    let kem = try sync.authEncap(recipientPublicKey: pkR, senderPrivateKey: skS, ephemeralPrivateKey: skE)
    let dhE = try crypto.x25519SharedSecret(privateKey: skE, publicKey: pkR)
    let dhS = try crypto.x25519SharedSecret(privateKey: skS, publicKey: pkR)
    try vector.check("enc", kem.enc)
    try vector.check("ephemeralDH", dhE)
    try vector.check("senderDH", dhS)
    try vector.check("kemContext", kem.enc + pkR + pkS)
    let kemSuite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
    try vector.check("eaePRK", sync.labeledExtract(suite: kemSuite, label: "eae_prk", ikm: dhE + dhS))
    try vector.check("sharedSecret", kem.sharedSecret)
    let info = try Wire.labeled("pairing-pq", offer.pairingID, address.bytes, pkR, pkS, mlkemPublic, request.requestHash)
    try vector.check("info", info)
    let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
    try vector.check("pskIDHash", Data(schedule.context.dropFirst().prefix(32)))
    try vector.check("infoHash", Data(schedule.context.suffix(32)))
    try vector.check("keyScheduleContext", schedule.context)
    try vector.check("secret", schedule.secret)
    try vector.check("exporterSecret", schedule.exporterSecret)
    let exporterContext = Data("yank-sync/1/pairing-pq".utf8)
    try vector.check("exporterContext", String(decoding: exporterContext, as: UTF8.self))
    let exporter = try sync.hpkeExport(exporterSecret: schedule.exporterSecret, context: exporterContext, count: 32)
    try vector.check("exporter", exporter)
    let openedExporter = try sync.pairingExporter(recipientPrivateKey: skR, senderPublicKey: pkS,
                                                  encapsulated: kem.enc, info: info)
    guard openedExporter == exporter else {
        throw VectorMismatch(field: "cryptokitExporter", expected: Wire.hex(exporter), actual: Wire.hex(openedExporter))
    }

    let hybridSalt = Data("yank-sync/1/pairing-hybrid".utf8)
    try vector.check("hybridSalt", hybridSalt)
    let hybridIKM = exporter + mlkemShared
    try vector.check("hybridIKM", hybridIKM)
    let hybridPRK = try crypto.hkdfExtract(salt: hybridSalt, ikm: hybridIKM)
    try vector.check("hybridPRK", hybridPRK)
    let seedKeyInfo = try Wire.labeled("pairing-seed-key")
    try vector.check("seedKeyInfo", seedKeyInfo)
    let seedOKM = try crypto.hkdfExpand(prk: hybridPRK, info: seedKeyInfo, count: 44)
    try vector.check("seedOKM", seedOKM)
    let seedKey = Data(seedOKM.prefix(32))
    let seedNonce = Data(seedOKM.dropFirst(32))
    try vector.check("seedKey", seedKey)
    try vector.check("seedNonce", seedNonce)
    let seedPlaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
    try vector.check("seedPlaintext", seedPlaintext)
    let hybridAAD = try Wire.labeled("pairing-hybrid-aad", offer.pairingID, address.bytes, pkR, pkS, mlkemPublic,
                                    mlkemCiphertext, kem.enc, request.requestHash, capability)
    try vector.check("hybridAAD", hybridAAD)
    let seedCiphertext = try crypto.gcmSeal(key: seedKey, nonce: seedNonce, plaintext: seedPlaintext, aad: hybridAAD)
    try vector.check("seedCiphertext", seedCiphertext)
    let sealed = kem.enc + mlkemCiphertext + seedCiphertext
    try vector.check("sealed", sealed)

    let responseNonce = try requiredHex(pairing, "responseNonce")
    let responsePlaintext = try Wire.frame([pkS, random, sealed])
    try vector.check("responsePlaintext", responsePlaintext)
    let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, pkR, request.requestHash)
    try vector.check("responseAAD", responseAAD)
    let response = try sync.sealPairingEnvelope(responsePlaintext, key: offer.keys.response, nonce: responseNonce, aad: responseAAD)
    try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
    try vector.check("response", response)
    let opened = try sync.openPairingResponse(response, request: request, now: requiredNumber(pairing, "openTime"))
    guard opened == seed else {
        throw VectorMismatch(field: "openedSeed", expected: Wire.hex(seed), actual: Wire.hex(opened))
    }
    try vector.finish()
}

private func checkPairingPQClassical(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives,
                                     account: [String: String], pairing: [String: String], pq: [String: String],
                                     hpke: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let address = try SyncServerAddress(requiredText(pairing, "serverAddress"))
    let skS = try requiredHex(pairing, "senderPrivateKey")
    let skR = try requiredHex(pairing, "recipientPrivateKey")
    let capability = try vector.bytes("capability")
    guard capability.count == 1, capability[0] == 1 else {
        throw VectorMismatch(field: "capability", expected: "01", actual: Wire.hex(capability))
    }
    let offer = try sync.makePairingOffer(address: address, now: requiredNumber(pairing, "offerTime"), privateKey: skS,
                                          random: requiredHex(pairing, "random"), capability: capability[0])
    try vector.check("pairingID", offer.pairingID)
    try requireDifferent("pairingID", offer.pairingID, requiredHex(pairing, "pairingID"))
    let hybridPairingID = try requiredHex(pq, "pairingID")
    guard offer.pairingID == hybridPairingID else {
        throw VectorMismatch(field: "pairingID", expected: Wire.hex(hybridPairingID), actual: Wire.hex(offer.pairingID))
    }
    let requestNonce = try requiredHex(pairing, "requestNonce")
    let request = try sync.makePairingRequest(commitment: offer.commitment, address: address,
                                              now: requiredNumber(pairing, "requestTime"), privateKey: skR,
                                              nonce: requestNonce, capability: capability[0])
    let requestAAD = try Wire.labeled("pairing-request", offer.pairingID, address.bytes)
    try vector.check("requestAAD", requestAAD)
    try vector.check("requestPlaintext", request.publicKey)
    try requireDifferent("requestPlaintext", request.publicKey, requiredHex(pq, "requestPlaintext"))
    try vector.check("requestCiphertext", Data(request.message.dropFirst(1 + requestNonce.count)))
    try vector.check("request", request.message)
    try vector.check("requestSHA256", request.requestHash)
    let confirmInput = try Wire.labeled("pairing-confirm", offer.pairingID, address.bytes, request.publicKey)
    try vector.check("confirmationInput", confirmInput)
    try vector.check("confirmationSHA256", crypto.sha256(confirmInput))
    let confirmBits = try sync.confirmationBits(pairingID: offer.pairingID, address: address, publicKey: request.publicKey)
    try vector.check("confirmationBits", confirmBits)
    let confirmCheck = try Wire.labeled("confirm-check", confirmBits)
    try vector.check("confirmationCheckInput", confirmCheck)
    try vector.check("confirmationCheckSHA256", crypto.sha256(confirmCheck))
    try vector.check("confirmation", request.confirmation)
    try requireDifferent("confirmation", request.confirmation, requiredText(pq, "confirmation"))

    let skE = try requiredHex(hpke, "ephemeralPrivateKey")
    let info = try Wire.labeled("pairing-seed", offer.pairingID, address.bytes, request.publicKey, offer.publicKey,
                                request.requestHash)
    try vector.check("info", info)
    try vector.check("aad", Data())
    let kem = try sync.authEncap(recipientPublicKey: request.publicKey, senderPrivateKey: skS, ephemeralPrivateKey: skE)
    try vector.check("enc", kem.enc)
    let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
    let seedPlaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
    let ciphertext = try crypto.gcmSeal(key: schedule.key, nonce: schedule.baseNonce, plaintext: seedPlaintext, aad: Data())
    try vector.check("ciphertext", ciphertext)
    let sealed = kem.enc + ciphertext
    try vector.check("sealed", sealed)
    let now = try requiredNumber(pairing, "approvalTime")
    let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation, offer: offer, now: now)
    let responseNonce = try requiredHex(pairing, "responseNonce")
    let response = try sync.makePairingResponse(seed: seed, approval: approval, now: now, nonce: responseNonce,
                                                ephemeralPrivateKey: skE)
    let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, request.publicKey, request.requestHash)
    try vector.check("responseAAD", responseAAD)
    try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
    try vector.check("response", response)
    let opened = try sync.openPairingResponse(response, request: request, now: requiredNumber(pairing, "openTime"))
    guard opened == seed else {
        throw VectorMismatch(field: "openedSeed", expected: Wire.hex(seed), actual: Wire.hex(opened))
    }
    try vector.finish()
}

private func checkPairingPQReject(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives,
                                  pairing: [String: String], pq: [String: String], hpke: [String: String]) throws {
    let address = try SyncServerAddress(requiredText(pairing, "serverAddress"))
    let pkS = try requiredHex(pairing, "senderPublicKey")
    let pkR = try requiredHex(pairing, "recipientPublicKey")
    let random = try requiredHex(pairing, "random")
    let skS = try requiredHex(pairing, "senderPrivateKey")
    let tampered = try vector.bytes("tamperedCapability")
    guard tampered.count == 1, tampered[0] == 0 else {
        throw VectorMismatch(field: "tamperedCapability", expected: "00", actual: Wire.hex(tampered))
    }
    let commitInput = try Wire.labeled("pairing-commit", pkS, random, tampered)
    try vector.check("tamperedCommitInput", commitInput)
    try vector.check("tamperedCommitSHA256", crypto.sha256(commitInput))
    let classicalOffer = try sync.makePairingOffer(address: address, now: requiredNumber(pairing, "offerTime"),
                                                   privateKey: skS, random: random, capability: 0)
    try vector.check("tamperedCommitment", classicalOffer.commitment)
    let classicalCommitment = try requiredHex(pairing, "commitment")
    guard classicalOffer.commitment == classicalCommitment else {
        throw VectorMismatch(field: "tamperedCommitment", expected: Wire.hex(classicalCommitment),
                             actual: Wire.hex(classicalOffer.commitment))
    }
    try requireDifferent("tamperedCommitment", classicalOffer.commitment, requiredHex(pq, "commitment"))

    let pqCommitment = try requiredHex(pq, "commitment")
    let kept = try Wire.labeled("pairing-check", pqCommitment, tampered)
    try vector.check("keptCheckInput", kept)
    let keptHash = try crypto.sha256(kept)
    try vector.check("keptCheckSHA256", keptHash)
    try requireDifferent("keptCheckSHA256", keptHash, requiredHex(pq, "pairingCheckSHA256"))
    let rawCode = try requiredText(pq, "pairingCode").replacingOccurrences(of: "-", with: "")
    guard rawCode.count == 25 else {
        throw VectorMismatch(field: "pairingCode", expected: "25", actual: String(rawCode.count))
    }
    var edited = Array(rawCode)
    edited[20] = "0"
    try expectError(.invalidCheckCharacters, field: "editedCapability") {
        _ = try sync.readPairingCode(String(edited))
    }

    let strippedPlain = try Wire.frame([pkR])
    try vector.check("strippedRequestPlaintext", strippedPlain)
    try requireDifferent("strippedRequestPlaintext", strippedPlain, requiredHex(pq, "requestPlaintext"))
    let pairingID = try requiredHex(pq, "pairingID")
    let strippedConfirmation = try Wire.labeled("pairing-confirm-pq", pairingID, address.bytes, pkR)
    try vector.check("strippedConfirmationInput", strippedConfirmation)
    try requireDifferent("strippedConfirmationInput", strippedConfirmation, requiredHex(pq, "confirmationInput"))
    let capability = try requiredHex(pq, "capability")
    let enc = try requiredHex(pq, "enc")
    let requestHash = try requiredHex(pq, "requestSHA256")
    let strippedAAD = try Wire.labeled("pairing-hybrid-aad", pairingID, address.bytes, pkR, pkS, enc, requestHash, capability)
    try vector.check("strippedHybridAAD", strippedAAD)
    try expectError(.authenticationFailed, field: "strippedHybridAAD") {
        _ = try crypto.gcmOpen(key: requiredHex(pq, "seedKey"), nonce: requiredHex(pq, "seedNonce"),
                               ciphertext: requiredHex(pq, "seedCiphertext"), aad: strippedAAD)
    }

    let classicalInfo = try Wire.labeled("pairing-seed", pairingID, address.bytes, pkR, pkS, requestHash)
    try vector.check("classicalInfo", classicalInfo)
    let classicalSealed = try sync.hpkeSeal(requiredHex(pq, "seedPlaintext"), recipientPublicKey: pkR, senderPrivateKey: skS,
                                            info: classicalInfo, aad: Data(),
                                            ephemeralPrivateKey: requiredHex(hpke, "ephemeralPrivateKey"))
    try vector.check("classicalSealed", classicalSealed)
    guard classicalSealed.count < 32 + 1088 else {
        throw VectorMismatch(field: "classicalSealed", expected: "shorter than a hybrid seal",
                             actual: String(classicalSealed.count))
    }
    try expectError(.invalidLength, field: "classicalDecapsulation") {
        _ = try sync.mlkemDecapsulate(seed: requiredHex(pq, "mlkemSeed"), ciphertext: Data(classicalSealed.dropFirst(32)))
    }
    try expectError(.authenticationFailed, field: "classicalSeedOpen") {
        _ = try crypto.gcmOpen(key: requiredHex(pq, "seedKey"), nonce: requiredHex(pq, "seedNonce"),
                               ciphertext: Data(classicalSealed.dropFirst(32)), aad: requiredHex(pq, "hybridAAD"))
    }
    let responseAAD = try Wire.labeled("pairing-response", pairingID, address.bytes, pkR, requestHash)
    try vector.check("classicalResponseAAD", responseAAD)
    let responseNonce = try requiredHex(pairing, "responseNonce")
    let classicalResponse = try sync.sealPairingEnvelope(Wire.frame([pkS, random, classicalSealed]),
                                                         key: requiredHex(pq, "responseKey"), nonce: responseNonce,
                                                         aad: responseAAD)
    try vector.check("classicalResponse", classicalResponse)
    let hybridOffer = try sync.makePairingOffer(address: address, now: requiredNumber(pairing, "offerTime"),
                                                privateKey: skS, random: random, capability: 1)
    let hybridRequest = try sync.makePairingRequest(commitment: hybridOffer.commitment, address: address,
                                                    now: requiredNumber(pairing, "requestTime"),
                                                    privateKey: requiredHex(pairing, "recipientPrivateKey"),
                                                    nonce: requiredHex(pairing, "requestNonce"), capability: 1,
                                                    mlkemSeed: requiredHex(pq, "mlkemSeed"))
    try expectError(.senderKeyMismatch, field: "classicalResponseToHybrid") {
        _ = try sync.openPairingResponse(classicalResponse, request: hybridRequest,
                                         now: requiredNumber(pairing, "openTime"))
    }
    try vector.finish()
}

private func checkInboxPQ(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, account: [String: String]) throws {
    let seed = try requiredHex(account, "seed")
    let keys = try sync.accountKeys(seed: seed)
    let itemID = try vector.bytes("itemID")
    try vector.check("inboxKeyInfo", Wire.labeled("inbox-key"))
    try vector.check("xwingSeedInfo", Wire.labeled("inbox-xwing-seed"))
    try vector.check("inboxScalar", keys.inboxKey)
    let xwingSeed = try sync.inboxXWingSeed(seed: seed)
    try vector.check("xwingSeed", xwingSeed)
    try vector.check("inboxPublic", crypto.x25519PublicKey(privateKey: keys.inboxKey))
    try vector.check("xwingPublic", sync.xwingPublicKey(seed: xwingSeed))
    try vector.check("record", sync.inboxKeyRecord(keys))
    let info = try Wire.labeled("inbox-pq", keys.accountID, itemID)
    try vector.check("info", info)
    try vector.check("aad", Data())
    let json = try Data(vector.text("json").utf8)
    let padded = try YankSync.padRecord(json)
    try vector.check("padded", padded)
    let opened = try sync.openXWing(seed: xwingSeed, info: info, encapsulated: vector.bytes("enc"),
                                    ciphertext: vector.bytes("ciphertext"))
    guard opened == padded else {
        throw VectorMismatch(field: "openedInbox", expected: Wire.hex(padded), actual: Wire.hex(opened))
    }
    try vector.finish()
}

private func requireDifferent(_ field: String, _ actual: Data, _ other: Data) throws {
    guard actual != other else {
        throw VectorMismatch(field: field, expected: "different", actual: Wire.hex(actual))
    }
}

private func requireDifferent(_ field: String, _ actual: String, _ other: String) throws {
    guard actual != other else {
        throw VectorMismatch(field: field, expected: "different", actual: actual)
    }
}

private func requiredText(_ fields: [String: String], _ name: String) throws -> String {
    guard let value = fields[name] else {
        throw VectorMismatch(field: name, expected: "present", actual: "missing")
    }
    return value
}

private func requiredHex(_ fields: [String: String], _ name: String) throws -> Data {
    guard let source = fields[name] else {
        throw VectorMismatch(field: name, expected: "present", actual: "missing")
    }
    return try fixtureHex(source, field: name)
}

private func requiredNumber(_ fields: [String: String], _ name: String) throws -> UInt64 {
    let bytes = try requiredHex(fields, name)
    guard bytes.count == 8 else {
        throw VectorMismatch(field: name, expected: "0000000000000000", actual: Wire.hex(bytes))
    }
    return Wire.readInteger(bytes, as: UInt64.self)
}

func decodeHex(_ text: String) -> Data? {
    let source = Array(text.utf8)
    guard source.count.isMultiple(of: 2) else { return nil }
    var bytes = Data()
    bytes.reserveCapacity(source.count / 2)
    for index in stride(from: 0, to: source.count, by: 2) {
        guard let high = hexNibble(source[index]), let low = hexNibble(source[index + 1]) else { return nil }
        bytes.append(high << 4 | low)
    }
    return bytes
}

private func hexNibble(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: return byte - 0x30
    case 0x61...0x66: return byte - 0x61 + 10
    default: return nil
    }
}

private func checkPublishedHPKE(_ sync: YankSync) throws {
    let recipient = try fixtureHex("47f1eee3670dfaaf27c30a83d06ee9f257af174727c17b35328ef730dfc1cd81")
    let recipientPublic = try fixtureHex("3668d659cec6f338f4f8dc6da6733118d2a633f186a3c1415c895111a8eb7c7d")
    let sender = try fixtureHex("98fdf9b9773578a79d4ba82fbe483c74cc2e3b8d9525d148a18969fd79a74876")
    let senderPublic = try fixtureHex("4a91c3d0893433f5e31a79fc520f885527a1bc60bf2b0c72693dd7f0b2e41a5a")
    let ephemeral = try fixtureHex("805b278cabd22c9dbd461bf25771703eda4950ed3ef35b369163097899555356")
    let enc = try fixtureHex("9e59f4b1fa5c876f684765290c34e51145894cc4f244342b9fb1a4bdfd8bb426")
    let ciphertext = try fixtureHex("10b964283ac2cc0bdc4c85ab617291b446bf3832e9359b2c3a0facc50ea75a3c1afd08aeaacd6041d02eb560ec")
    let info = Data("Ode on a Grecian Urn".utf8)
    let aad = Data("Count-0".utf8)
    let plaintext = Data("Beauty is truth, truth beauty".utf8)
    try checkBytes("publishedHPKESeal", expected: enc + ciphertext) {
        try sync.hpkeSeal(plaintext, recipientPublicKey: recipientPublic, senderPrivateKey: sender,
                          info: info, aad: aad, ephemeralPrivateKey: ephemeral)
    }
    try checkBytes("publishedHPKEOpen", expected: plaintext) {
        try sync.hpkeOpen(enc + ciphertext, recipientPrivateKey: recipient, senderPublicKey: senderPublic,
                          info: info, aad: aad)
    }
}

private func checkEmptyFile(_ sync: YankSync, root: URL, id: Data, key: Data) throws {
    let input = try updatingHandle(root.appendingPathComponent("empty"))
    defer { try? input.close() }
    let sealed = try updatingHandle(root.appendingPathComponent("empty-sealed"))
    defer { try? sealed.close() }
    let output = try updatingHandle(root.appendingPathComponent("empty-opened"))
    defer { try? output.close() }

    let descriptor = try sync.sealFile(from: input, to: sealed, fileID: id, fileKey: key)
    try checkCount("emptyFileChunks", expected: 1, actual: Int(descriptor.chunks))
    let storedLength = try sealed.offset()
    try checkCount("emptyFileStoredLength", expected: 17, actual: Int(storedLength))
    try sealed.seek(toOffset: 0)
    try sync.openFile(from: sealed, to: output, descriptor: descriptor)
    try checkCount("emptyFileOpenedLength", expected: 0, actual: Int(output.offset()))
    let tagOffset = storedLength - 1
    try sealed.seek(toOffset: tagOffset)
    let tagEnd = try sealed.read(upToCount: 1) ?? Data()
    guard let last = tagEnd.first else {
        throw VectorMismatch(field: "emptyFileTag", expected: "01", actual: "")
    }
    try sealed.seek(toOffset: tagOffset)
    try sealed.write(contentsOf: Data([last ^ 1]))
    try sealed.seek(toOffset: 0)
    try expectError(.authenticationFailed, field: "emptyFileBadTag") {
        try sync.openFile(from: sealed, to: output, descriptor: descriptor)
    }
}

private func checkLibraryVectors(_ fixtures: [String: [String: String]], sync: YankSync,
                                 crypto: any SyncPrimitives, owner: AccountKeys) throws {
    let pin = Section(fixtures["library_pin", default: [:]])
    let rotation = Section(fixtures["library_rotation", default: [:]])
    let box = Section(fixtures["library_key", default: [:]])
    let activation = Section(fixtures["library_activation", default: [:]])
    let meta = Section(fixtures["library_meta", default: [:]])
    let snippet = Section(fixtures["library_snippet", default: [:]])

    let libraryID = try rotation.bytes("libraryID")
    let ownerPublicKey = try crypto.x25519PublicKey(privateKey: owner.inboxKey)
    try rotation.check("ownerAccountID", owner.accountID)
    try rotation.check("ownerInboxScalar", owner.inboxKey)
    try rotation.check("ownerInboxPublic", ownerPublicKey)
    try rotation.check("genesisInput", Wire.labeled("library-genesis", libraryID, owner.accountID, ownerPublicKey))
    let r1 = try sync.libraryGenesis(libraryID: libraryID, ownerID: owner.accountID, ownerInboxPublicKey: ownerPublicKey)
    try rotation.check("r1", r1)

    let seed = try pin.bytes("memberSeed")
    let member = try sync.accountKeys(seed: seed)
    let memberPublicKey = try crypto.x25519PublicKey(privateKey: member.inboxKey)
    try pin.check("memberSeedPRK", sync.seedPRK(seed))
    try pin.check("memberAccountIDInfo", Wire.labeled("account-id"))
    try pin.check("memberAccountID", member.accountID)
    try pin.check("memberInboxInfo", Wire.labeled("inbox-key"))
    try pin.check("memberInboxScalar", member.inboxKey)
    try pin.check("memberInboxPublic", memberPublicKey)
    let record = Data([1]) + memberPublicKey + Wire.integer(UInt16(0)) + Wire.integer(UInt16(0))
    let recordHash = try crypto.sha256(record)
    try pin.check("record", record)
    try pin.check("recordSHA256", recordHash)
    let server = try pin.bytes("server")
    let serverText = String(decoding: server, as: UTF8.self)
    let inviteID = try pin.bytes("inviteID")
    let libraryKey = try pin.bytes("libraryKey")
    let secret = try pin.bytes("secret")
    let epoch1 = UInt64(1)
    try pin.check("epoch", epoch1)
    let pinInfo = try Wire.labeled("library-pin-key")
    try pin.check("pinKeyInfo", pinInfo)
    try pin.check("pinKey", crypto.hkdfExpand(prk: secret, info: pinInfo, count: 32))
    try pin.check("macInput", Wire.labeled("library-pin", server, libraryID, inviteID, Wire.integer(epoch1),
                                          member.accountID, record, r1))
    try pin.check("tag", sync.libraryPinTag(secret: secret, server: serverText, libraryID: libraryID, inviteID: inviteID,
                                           epoch: epoch1, accountID: member.accountID, record: record, r: r1))
    let invite = SyncLibraryInviteLink(inviteID: inviteID, libraryID: libraryID, epoch: epoch1, r: r1,
                                       key: libraryKey, secret: secret, ownerInboxPublicKey: ownerPublicKey)
    let link = try invite.text(server: serverText)
    try pin.check("link", link)
    guard try SyncLibraryInviteLink(link, server: serverText) == invite else { throw SyncError.invalidPayload }

    let epoch2 = UInt64(2)
    try rotation.check("epoch", epoch2)
    let nonce = try rotation.bytes("attemptNonce")
    let survivors = [(owner.accountID, Data(count: 32)), (member.accountID, recordHash)]
        .sorted { $0.0.lexicographicallyPrecedes($1.0) }
        .reduce(into: Data()) { $0.append($1.0 + $1.1) }
    try rotation.check("survivors", survivors)
    try rotation.check("rotationInput", Wire.labeled("library-rotation", libraryID, Wire.integer(epoch2), r1, nonce, survivors))
    let r = try sync.libraryRotationID(libraryID: libraryID, epoch: epoch2, parentR: r1, nonce: nonce,
                                       owner: owner.accountHeader, pins: [member.accountHeader: recordHash])
    try rotation.check("r", r)
    let context = SyncLibraryBoxContext(server: serverText, libraryID: libraryID, epoch: epoch2, r: r,
                                        parentR: r1, memberAccountID: member.accountID)
    let libraryBoxInfo = try Wire.labeled("library-key", server, libraryID, Wire.integer(epoch2), r, r1, member.accountID)
    let newKey = try box.bytes("newKey")
    let json = "{\"v\":2,\"key\":\"\(Wire.base64URL(newKey))\",\"epoch\":\(epoch2)}"
    let padded = try YankSync.padRecord(Data(json.utf8))
    try box.check("json", json)
    try box.check("padded", padded)
    try checkLibraryHPKE(box, sync: sync, crypto: crypto, sender: owner, senderPublicKey: ownerPublicKey,
                         recipient: memberPublicKey, info: libraryBoxInfo, plaintext: padded) { ephemeral in
        let box = try sync.sealLibraryKeyBox(libraryKey: newKey, context: context, ownerInboxPrivateKey: owner.inboxKey,
                                             memberInboxPublicKey: memberPublicKey, ephemeralPrivateKey: ephemeral)
        guard try sync.openLibraryKeyBox(box, context: context, ownerInboxPublicKey: ownerPublicKey,
                                         inboxPrivateKey: member.inboxKey) == newKey else { throw SyncError.invalidPayload }
        return box
    }

    let activationInfo = try Wire.labeled("library-activate", server, libraryID, Wire.integer(epoch2), r, r1, member.accountID)
    try checkLibraryHPKE(activation, sync: sync, crypto: crypto, sender: owner, senderPublicKey: ownerPublicKey,
                         recipient: memberPublicKey, info: activationInfo, plaintext: Data()) { ephemeral in
        let proof = try sync.sealLibraryActivation(context: context, ownerInboxPrivateKey: owner.inboxKey,
                                                    memberInboxPublicKey: memberPublicKey, ephemeralPrivateKey: ephemeral)
        try sync.openLibraryActivation(proof, context: context, ownerInboxPublicKey: ownerPublicKey,
                                       inboxPrivateKey: member.inboxKey)
        return proof
    }

    let metaJSON = try meta.text("json")
    let metaSalt = try meta.bytes("writeSalt")
    let metadata = try sync.sealLibraryMeta(name: "Hello", libraryID: libraryID, epoch: epoch1, key: libraryKey, salt: metaSalt)
    try checkLibraryAEAD(meta, sync: sync, crypto: crypto, json: metaJSON, libraryKey: libraryKey, sealed: metadata,
                         info: Wire.labeled("library-meta", libraryID, Wire.integer(epoch1)),
                         aad: Wire.labeled("library-meta-aad", Wire.integer(epoch2), libraryID, Wire.integer(epoch1), metaSalt))
    guard try sync.openLibraryMeta(metadata, libraryID: libraryID, epoch: epoch1, key: libraryKey) == "Hello" else {
        throw SyncError.invalidPayload
    }

    let snippetID = try snippet.bytes("snippetID")
    let snippetJSON = try snippet.text("json")
    let snippetSalt = try snippet.bytes("writeSalt")
    let snippetRecord = try sync.sealLibrarySnippet(Data(snippetJSON.utf8), libraryID: libraryID, epoch: epoch1,
                                                   snippetID: snippetID, key: libraryKey, salt: snippetSalt)
    try checkLibraryAEAD(snippet, sync: sync, crypto: crypto, json: snippetJSON, libraryKey: libraryKey, sealed: snippetRecord,
                         info: Wire.labeled("library-snippet", libraryID, Wire.integer(epoch1), snippetID),
                         aad: Wire.labeled("library-snippet-aad", Wire.integer(epoch2), libraryID,
                                           Wire.integer(epoch1), snippetID, snippetSalt))
    guard try sync.openLibrarySnippet(snippetRecord, libraryID: libraryID, epoch: epoch1, snippetID: snippetID,
                                      key: libraryKey) == Data(snippetJSON.utf8) else { throw SyncError.invalidPayload }
    for section in [pin, rotation, box, activation, meta, snippet] { try section.finish() }
}

private func checkLibraryHPKE(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, sender: AccountKeys,
                               senderPublicKey: Data, recipient: Data, info: Data, plaintext: Data,
                               seal: (Data) throws -> SyncLibraryKeyBox) throws {
    let ephemeral = try vector.bytes("ephemeralPrivateKey")
    let suite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
    let hpkeSuite = Data("HPKE".utf8) + Wire.integer(UInt16(0x0020)) + Wire.integer(UInt16(1)) + Wire.integer(UInt16(2))
    let kem = try sync.authEncap(recipientPublicKey: recipient, senderPrivateKey: sender.inboxKey, ephemeralPrivateKey: ephemeral)
    let dhE = try crypto.x25519SharedSecret(privateKey: ephemeral, publicKey: recipient)
    let dhS = try crypto.x25519SharedSecret(privateKey: sender.inboxKey, publicKey: recipient)
    let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)

    try vector.check("info", info)
    try vector.check("aad", Data())
    try vector.check("plaintext", plaintext)
    try vector.check("mode", Data(schedule.context.prefix(1)))
    try vector.check("kemSuiteID", suite)
    try vector.check("hpkeSuiteID", hpkeSuite)
    try vector.check("enc", kem.enc)
    try vector.check("ephemeralDH", dhE)
    try vector.check("senderDH", dhS)
    try vector.check("kemContext", kem.enc + recipient + senderPublicKey)
    try vector.check("eaePRK", sync.labeledExtract(suite: suite, label: "eae_prk", ikm: dhE + dhS))
    try vector.check("sharedSecret", kem.sharedSecret)
    try vector.check("pskIDHash", Data(schedule.context.dropFirst().prefix(32)))
    try vector.check("infoHash", Data(schedule.context.suffix(32)))
    try vector.check("keyScheduleContext", schedule.context)
    try vector.check("secret", schedule.secret)
    try vector.check("key", schedule.key)
    try vector.check("baseNonce", schedule.baseNonce)

    let sealed = try seal(ephemeral)
    guard let enc = Wire.readBase64URL(sealed.enc), enc == kem.enc,
          let ciphertext = Wire.readBase64URL(sealed.ciphertext) else { throw SyncError.invalidPayload }
    try vector.check("ciphertext", ciphertext)
    try vector.check("sealed", enc + ciphertext)
}

private func checkLibraryAEAD(_ vector: Section, sync: YankSync, crypto: any SyncPrimitives, json: String,
                               libraryKey: Data, sealed: SealedSyncRecord, info: Data, aad: Data) throws {
    let prk = try crypto.hkdfExtract(salt: sealed.writeSalt, ikm: libraryKey)
    let expected = try sync.sealingMaterial(key: libraryKey, salt: sealed.writeSalt, info: info)
    try vector.check("info", info)
    try vector.check("aad", aad)
    try vector.check("prk", prk)
    try vector.check("okm", expected.key + expected.nonce)
    try vector.check("key", expected.key)
    try vector.check("nonce", expected.nonce)
    try vector.check("padded", YankSync.padRecord(Data(json.utf8)))
    try vector.check("ciphertext", sealed.ciphertext)
}
