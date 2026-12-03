// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

private final class VectorSection {
    private var fields: [String: String]

    init(_ fields: [String: String]) {
        self.fields = fields
    }

    func text(_ name: String) throws -> String {
        let value = fields.removeValue(forKey: name)
        return try #require(value, "Missing vector field \(name)")
    }

    func bytes(_ name: String) throws -> Data {
        let source = try text(name)
        let bytes = try hex(source)
        #expect(Wire.hex(bytes) == source, "Vector field \(name) must be lowercase hex")
        return bytes
    }

    func number(_ name: String) throws -> UInt64 {
        let bytes = try bytes(name)
        try #require(bytes.count == 8)
        return Wire.readInteger(bytes, as: UInt64.self)
    }

    func check(_ name: String, _ actual: Data) throws {
        #expect(try actual == bytes(name), "Vector field \(name)")
    }

    func check(_ name: String, _ actual: String) throws {
        #expect(try actual == text(name), "Vector field \(name)")
    }

    func check(_ name: String, _ actual: UInt64) throws {
        #expect(try actual == number(name), "Vector field \(name)")
    }

    func checkAllFieldsUsed() {
        #expect(fields.isEmpty, "Unchecked vector fields \(fields.keys.sorted())")
    }
}

@Suite(.enabled(if: TestBackend.primitives != nil))
struct SharedVectorsTests {
    @Test func reproducesAppendixC() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let url = repository.appendingPathComponent("docs/sync-protocol-vectors.json")
        let json = try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: url))
        #expect(Set(json.keys) == Set([
            "account", "pairing", "pairing_pq", "pairing_pq_classical", "pairing_pq_reject", "inbox_pq",
            "hpke", "record", "file", "push", "authority", "dpop",
            "library_pin", "library_rotation", "library_key", "library_activation", "library_meta", "library_snippet"
        ]))
        let account = try VectorSection(#require(json["account"]))
        let pairing = try VectorSection(#require(json["pairing"]))
        let pairingPQ = try VectorSection(#require(json["pairing_pq"]))
        let pairingPQClassical = try VectorSection(#require(json["pairing_pq_classical"]))
        let pairingPQReject = try VectorSection(#require(json["pairing_pq_reject"]))
        let inboxPQ = try VectorSection(#require(json["inbox_pq"]))
        let hpke = try VectorSection(#require(json["hpke"]))
        let record = try VectorSection(#require(json["record"]))
        let file = try VectorSection(#require(json["file"]))
        let push = try VectorSection(#require(json["push"]))
        let pairingFields = try #require(json["pairing"])
        let hpkeFields = try #require(json["hpke"])
        let pqFields = try #require(json["pairing_pq"])

        let seed = try account.bytes("seed")
        let keys = try checkAccount(account, sync: sync, seed: seed)
        try checkPairing(pairing, hpke: hpke, sync: sync, seed: seed)
        try checkPairingPQ(pairingPQ, sync: sync, seed: seed, pairing: pairingFields, hpke: hpkeFields)
        try checkPairingPQClassical(pairingPQClassical, sync: sync, seed: seed, pairing: pairingFields,
                                    pq: pqFields, hpke: hpkeFields)
        try checkPairingPQReject(pairingPQReject, sync: sync, pairing: pairingFields, pq: pqFields, hpke: hpkeFields)
        try checkInboxPQ(inboxPQ, sync: sync, seed: seed)
        let recordID = try checkRecord(record, sync: sync, keys: keys)
        try checkFile(file, sync: sync)
        try checkPush(push, sync: sync, keys: keys, recordID: recordID)
        try checkLibraryVectors(json, sync: sync, crypto: sync.crypto, owner: keys)
        for section in [account, pairing, pairingPQ, pairingPQClassical, pairingPQReject, inboxPQ, hpke, record, file, push] {
            section.checkAllFieldsUsed()
        }
    }

    private func checkAccount(_ vector: VectorSection, sync: YankSync, seed: Data) throws -> AccountKeys {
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
        try vector.check("accessKeySHA256", sync.crypto.sha256(accessKey))
        try vector.check("dataKey", keys.dataKey)
        try vector.check("pushKey", keys.pushKey)
        try vector.check("accountHeader", keys.accountHeader)
        try vector.check("authorizationHeader", "Bearer " + Wire.base64URL(accessKey))
        let check = try Wire.labeled("recovery-check", seed)
        try vector.check("recoveryCheckInput", check)
        try vector.check("recoveryCheckSHA256", sync.crypto.sha256(check))
        let recovery = try sync.recoveryKey(seed: seed)
        try vector.check("recoveryKey", recovery)
        #expect(try sync.readRecoveryKey(recovery) == seed)
        return keys
    }

    private func checkPairing(_ vector: VectorSection, hpke: VectorSection, sync: YankSync, seed: Data) throws {
        let address = try SyncServerAddress(vector.text("serverAddress"))
        try vector.check("serverAddressBytes", address.bytes)
        let skS = try vector.bytes("senderPrivateKey")
        let skR = try vector.bytes("recipientPrivateKey")
        let skE = try hpke.bytes("ephemeralPrivateKey")
        let random = try vector.bytes("random")
        let capability = try vector.bytes("capability")
        try #require(capability.count == 1)
        let offer = try sync.makePairingOffer(address: address, now: vector.number("offerTime"),
                                              privateKey: skS, random: random, capability: capability[0])
        try vector.check("offerExpiry", offer.expires)
        try vector.check("senderPublicKey", offer.publicKey)
        let commitInput = try Wire.labeled("pairing-commit", offer.publicKey, random, capability)
        try vector.check("commitInput", commitInput)
        try vector.check("commitSHA256", sync.crypto.sha256(commitInput))
        try vector.check("commitment", offer.commitment)
        let pairingCheck = try Wire.labeled("pairing-check", offer.commitment, capability)
        try vector.check("pairingCheckInput", pairingCheck)
        try vector.check("pairingCheckSHA256", sync.crypto.sha256(pairingCheck))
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
        try vector.check("confirmationSHA256", sync.crypto.sha256(confirmInput))
        try vector.check("confirmationBits", confirmBits)
        try vector.check("confirmationCheckInput", confirmCheck)
        try vector.check("confirmationCheckSHA256", sync.crypto.sha256(confirmCheck))
        try vector.check("confirmation", request.confirmation)

        let now = try vector.number("approvalTime")
        let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation,
                                                      offer: offer, now: now)
        #expect(approval.requestHash == request.requestHash)
        let responseNonce = try vector.bytes("responseNonce")
        let response = try sync.makePairingResponse(seed: seed, approval: approval, now: now,
                                                    nonce: responseNonce, ephemeralPrivateKey: skE)
        let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, pkR, request.requestHash)
        let responsePlain = try sync.openPairingEnvelope(response, key: offer.keys.response, aad: responseAAD)
        try vector.check("responseAAD", responseAAD)
        try vector.check("responsePlaintext", responsePlain)
        try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
        try vector.check("response", response)
        #expect(try sync.openPairingResponse(response, request: request, now: vector.number("openTime")) == seed)

        let sealed = try Wire.fields(responsePlain, sizes: 32, 16, 84)[2]
        let info = try Wire.labeled("pairing-seed", offer.pairingID, address.bytes, pkR, offer.publicKey, request.requestHash)
        try checkHPKE(hpke, sync: sync, request: request, offer: offer, ephemeral: skE, info: info, sealed: sealed,
                      plaintext: Wire.frame([seed, Wire.integer(offer.expires)]))
    }

    private func checkHPKE(_ vector: VectorSection, sync: YankSync, request: PairingRequest, offer: PairingOffer,
                           ephemeral: Data, info: Data, sealed: Data, plaintext: Data) throws {
        let kemSuite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
        let hpkeSuite = Data("HPKE".utf8) + Wire.integer(UInt16(0x0020)) +
            Wire.integer(UInt16(0x0001)) + Wire.integer(UInt16(0x0002))
        try vector.check("kemSuiteID", kemSuite)
        try vector.check("hpkeSuiteID", hpkeSuite)
        let pkR = request.publicKey
        let kem = try sync.authEncap(recipientPublicKey: pkR, senderPrivateKey: offer.privateKey,
                                     ephemeralPrivateKey: ephemeral)
        let dhE = try sync.crypto.x25519SharedSecret(privateKey: ephemeral, publicKey: pkR)
        let dhS = try sync.crypto.x25519SharedSecret(privateKey: offer.privateKey, publicKey: pkR)
        try vector.check("enc", kem.enc)
        try vector.check("ephemeralDH", dhE)
        try vector.check("senderDH", dhS)
        try vector.check("kemContext", kem.enc + pkR + offer.publicKey)
        try vector.check("eaePRK", sync.labeledExtract(suite: kemSuite, label: "eae_prk", ikm: dhE + dhS))
        try vector.check("sharedSecret", kem.sharedSecret)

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
        try vector.check("plaintext", plaintext)
        try vector.check("ciphertext", Data(sealed.dropFirst(kem.enc.count)))
        try vector.check("sealed", sealed)
        #expect(try sync.hpkeOpen(sealed, recipientPrivateKey: request.privateKey, senderPublicKey: offer.publicKey,
                                  info: info, aad: Data()) == plaintext)
    }

    private func checkRecord(_ vector: VectorSection, sync: YankSync, keys: AccountKeys) throws -> Data {
        let id = try vector.bytes("id")
        let salt = try vector.bytes("writeSalt")
        let json = try Data(vector.text("json").utf8)
        let collection = try #require(RecordCollection(rawValue: vector.text("collection")))
        let info = try sync.recordInfo(collection: collection, recordID: id)
        try vector.check("fixedRecordID", YankSync.fixedRecordID)
        try vector.check("info", info)
        try vector.check("aad", sync.recordAAD(accountID: keys.accountID, collection: collection, recordID: id, writeSalt: salt))
        try checkMaterial(vector, sync: sync, key: keys.dataKey, salt: salt, info: info)
        let padded = try YankSync.padRecord(json)
        try vector.check("jsonLengthPrefix", Data(padded.prefix(4)))
        try vector.check("padded", padded)
        let sealed = try sync.sealRecord(json, accountID: keys.accountID, dataKey: keys.dataKey,
                                         collection: collection, recordID: id, writeSalt: salt)
        try vector.check("ciphertext", sealed.ciphertext)
        #expect(try sync.openRecord(sealed, accountID: keys.accountID, dataKey: keys.dataKey,
                                    collection: collection, recordID: id) == json)
        return id
    }

    private func checkFile(_ vector: VectorSection, sync: YankSync) throws {
        let scratch = try ScratchFiles()
        defer { #expect(throws: Never.self) { try scratch.remove() } }
        let source = try scratch.handle("source")
        let stored = try scratch.handle("stored")
        let opened = try scratch.handle("opened")
        let length = try vector.number("length")
        let modulo = try vector.number("patternModulo")
        try #require(length == 2 * 1_048_576 + 5)
        try #require(modulo == 251)
        let chunkSize = YankSync.fileChunkSize
        try vector.check("chunkSize", UInt64(chunkSize))
        for offset in stride(from: 0, to: Int(length), by: chunkSize) {
            let bytes = Data((offset..<min(offset + chunkSize, Int(length))).map { UInt8($0 % Int(modulo)) })
            try source.write(contentsOf: bytes)
        }
        try source.seek(toOffset: 0)
        let id = try vector.bytes("id")
        try vector.check("aad", sync.fileAAD(id))
        let descriptor = try sync.sealFile(from: source, to: stored, fileID: id, fileKey: vector.bytes("key"))
        #expect(descriptor.length == length)
        try vector.check("chunks", descriptor.chunks)
        try vector.check("sha256", descriptor.sha256)
        for index in 0..<descriptor.chunks {
            try vector.check("chunk\(index)Nonce", sync.fileNonce(index: index, final: index == descriptor.chunks - 1))
        }
        try vector.check("storedLength", stored.offset())
        try stored.seek(toOffset: 0)
        try vector.check("storedSHA256", hash(stored, using: sync.crypto))
        try stored.seek(toOffset: 0)
        try sync.openFile(from: stored, to: opened, descriptor: descriptor)
        #expect(try opened.offset() == length)
        try opened.seek(toOffset: 0)
        #expect(try hash(opened, using: sync.crypto) == descriptor.sha256)
    }

    private func hash(_ file: FileHandle, using crypto: any SyncPrimitives) throws -> Data {
        var hash = try crypto.makeSHA256()
        while let bytes = try file.read(upToCount: 65536), !bytes.isEmpty {
            try hash.update(bytes)
        }
        return try hash.finalize()
    }

    private func checkPush(_ vector: VectorSection, sync: YankSync, keys: AccountKeys, recordID: Data) throws {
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
        try checkMaterial(vector, sync: sync, key: keys.pushKey, salt: salt, info: info)
        let json = try sync.pushJSON(text, clipID: recordID, expires: expires, id: id)
        try vector.check("json", String(decoding: json, as: UTF8.self))
        let payload = try sync.sealPushClip(text, clipID: recordID, expires: expires, now: now, accountID: keys.accountID,
                                            deviceID: device, pushKey: keys.pushKey, id: id, salt: salt)
        try vector.check("payload", payload)
        let opened = try sync.openPushClip(payload, now: now, accountID: keys.accountID, deviceID: device, pushKey: keys.pushKey)
        #expect(opened == SyncPushClip(id: id, clipID: recordID, text: text, expires: expires))
    }

    private func checkPairingPQ(_ vector: VectorSection, sync: YankSync, seed: Data, pairing: [String: String],
                                hpke: [String: String]) throws {
        let address = try SyncServerAddress(stored(pairing, "serverAddress"))
        let capability = try vector.bytes("capability")
        try #require(capability.count == 1 && capability[0] == 1)
        let random = try storedBytes(pairing, "random")
        let offer = try sync.makePairingOffer(address: address, now: storedNumber(pairing, "offerTime"),
                                              privateKey: storedBytes(pairing, "senderPrivateKey"), random: random,
                                              capability: capability[0])
        #expect(try offer.publicKey == storedBytes(pairing, "senderPublicKey"))
        #expect(try offer.expires == storedNumber(pairing, "offerExpiry"))
        let commitInput = try Wire.labeled("pairing-commit", offer.publicKey, random, capability)
        try vector.check("commitInput", commitInput)
        try vector.check("commitSHA256", sync.crypto.sha256(commitInput))
        try vector.check("commitment", offer.commitment)
        let pairingCheck = try Wire.labeled("pairing-check", offer.commitment, capability)
        try vector.check("pairingCheckInput", pairingCheck)
        try vector.check("pairingCheckSHA256", sync.crypto.sha256(pairingCheck))
        try vector.check("pairingCode", offer.code)
        let rawCode = offer.code.replacingOccurrences(of: "-", with: "")
        #expect(rawCode.count == 25)
        #expect(rawCode[rawCode.index(rawCode.startIndex, offsetBy: 20)] == "1")
        #expect(try sync.readPairingCode(offer.code) == offer.commitment)
        try vector.check("pairingPRK", sync.pairingPRK(offer.commitment))
        try vector.check("pairingID", offer.pairingID)
        try vector.check("requestKey", offer.keys.request)
        try vector.check("responseKey", offer.keys.response)

        let mlkemSeed = try vector.bytes("mlkemSeed")
        let mlkemPublic = try sync.mlkemPublicKey(seed: mlkemSeed)
        try vector.check("mlkemPublicKey", mlkemPublic)
        let mlkemRandom = try vector.bytes("mlkemRandom")
        #expect(mlkemRandom.count == 32)
        let mlkemCiphertext = try vector.bytes("mlkemCiphertext")
        try vector.check("mlkemShared", sync.mlkemDecapsulate(seed: mlkemSeed, ciphertext: mlkemCiphertext))
        let requestNonce = try storedBytes(pairing, "requestNonce")
        let request = try sync.makePairingRequest(commitment: offer.commitment, address: address,
                                                  now: storedNumber(pairing, "requestTime"),
                                                  privateKey: storedBytes(pairing, "recipientPrivateKey"),
                                                  nonce: requestNonce, capability: capability[0], mlkemSeed: mlkemSeed)
        #expect(try request.publicKey == storedBytes(pairing, "recipientPublicKey"))
        #expect(request.mlkemPublicKey == mlkemPublic)
        try vector.check("requestPlaintext", Wire.frame([request.publicKey, mlkemPublic]))
        try vector.check("requestAAD", Wire.labeled("pairing-request-pq", offer.pairingID, address.bytes))
        try vector.check("requestCiphertext", Data(request.message.dropFirst(1 + requestNonce.count)))
        try vector.check("request", request.message)
        try vector.check("requestSHA256", request.requestHash)
        let confirmInput = try Wire.labeled("pairing-confirm-pq", offer.pairingID, address.bytes, request.publicKey, mlkemPublic)
        try vector.check("confirmationInput", confirmInput)
        try vector.check("confirmationSHA256", sync.crypto.sha256(confirmInput))
        let confirmBits = try sync.confirmationBits(pairingID: offer.pairingID, address: address,
                                                    publicKey: request.publicKey, mlkemPublicKey: mlkemPublic)
        try vector.check("confirmationBits", confirmBits)
        let confirmCheck = try Wire.labeled("confirm-check", confirmBits)
        try vector.check("confirmationCheckInput", confirmCheck)
        try vector.check("confirmationCheckSHA256", sync.crypto.sha256(confirmCheck))
        try vector.check("confirmation", request.confirmation)
        let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation,
                                                      offer: offer, now: storedNumber(pairing, "approvalTime"))
        #expect(approval.requestHash == request.requestHash)

        let skE = try vector.bytes("ephemeralPrivateKey")
        #expect(try skE == storedBytes(hpke, "ephemeralPrivateKey"))
        let kem = try sync.authEncap(recipientPublicKey: request.publicKey, senderPrivateKey: offer.privateKey,
                                     ephemeralPrivateKey: skE)
        let dhE = try sync.crypto.x25519SharedSecret(privateKey: skE, publicKey: request.publicKey)
        let dhS = try sync.crypto.x25519SharedSecret(privateKey: offer.privateKey, publicKey: request.publicKey)
        try vector.check("enc", kem.enc)
        try vector.check("ephemeralDH", dhE)
        try vector.check("senderDH", dhS)
        try vector.check("kemContext", kem.enc + request.publicKey + offer.publicKey)
        let kemSuite = Data("KEM".utf8) + Wire.integer(UInt16(0x0020))
        try vector.check("eaePRK", sync.labeledExtract(suite: kemSuite, label: "eae_prk", ikm: dhE + dhS))
        try vector.check("sharedSecret", kem.sharedSecret)
        let info = try Wire.labeled("pairing-pq", offer.pairingID, address.bytes, request.publicKey, offer.publicKey,
                                    mlkemPublic, request.requestHash)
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
        #expect(try sync.pairingExporter(recipientPrivateKey: storedBytes(pairing, "recipientPrivateKey"),
                                         senderPublicKey: offer.publicKey, encapsulated: kem.enc, info: info) == exporter)
        let hybridSalt = Data("yank-sync/1/pairing-hybrid".utf8)
        try vector.check("hybridSalt", hybridSalt)
        let mlkemShared = try sync.mlkemDecapsulate(seed: mlkemSeed, ciphertext: mlkemCiphertext)
        let hybridIKM = exporter + mlkemShared
        try vector.check("hybridIKM", hybridIKM)
        let hybridPRK = try sync.crypto.hkdfExtract(salt: hybridSalt, ikm: hybridIKM)
        try vector.check("hybridPRK", hybridPRK)
        let seedKeyInfo = try Wire.labeled("pairing-seed-key")
        try vector.check("seedKeyInfo", seedKeyInfo)
        let seedOKM = try sync.crypto.hkdfExpand(prk: hybridPRK, info: seedKeyInfo, count: 44)
        try vector.check("seedOKM", seedOKM)
        let seedKey = Data(seedOKM.prefix(32))
        let seedNonce = Data(seedOKM.dropFirst(32))
        try vector.check("seedKey", seedKey)
        try vector.check("seedNonce", seedNonce)
        let seedPlaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
        try vector.check("seedPlaintext", seedPlaintext)
        let hybridAAD = try Wire.labeled("pairing-hybrid-aad", offer.pairingID, address.bytes, request.publicKey,
                                        offer.publicKey, mlkemPublic, mlkemCiphertext, kem.enc, request.requestHash, capability)
        try vector.check("hybridAAD", hybridAAD)
        let seedCiphertext = try sync.crypto.gcmSeal(key: seedKey, nonce: seedNonce, plaintext: seedPlaintext, aad: hybridAAD)
        try vector.check("seedCiphertext", seedCiphertext)
        let sealed = kem.enc + mlkemCiphertext + seedCiphertext
        try vector.check("sealed", sealed)
        let responseNonce = try storedBytes(pairing, "responseNonce")
        let responsePlaintext = try Wire.frame([offer.publicKey, random, sealed])
        try vector.check("responsePlaintext", responsePlaintext)
        let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, request.publicKey,
                                           request.requestHash)
        try vector.check("responseAAD", responseAAD)
        let response = try sync.sealPairingEnvelope(responsePlaintext, key: offer.keys.response, nonce: responseNonce,
                                                    aad: responseAAD)
        try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
        try vector.check("response", response)
        #expect(try sync.openPairingResponse(response, request: request, now: storedNumber(pairing, "openTime")) == seed)
    }

    private func checkPairingPQClassical(_ vector: VectorSection, sync: YankSync, seed: Data, pairing: [String: String],
                                         pq: [String: String], hpke: [String: String]) throws {
        let address = try SyncServerAddress(stored(pairing, "serverAddress"))
        let capability = try vector.bytes("capability")
        try #require(capability.count == 1 && capability[0] == 1)
        let offer = try sync.makePairingOffer(address: address, now: storedNumber(pairing, "offerTime"),
                                              privateKey: storedBytes(pairing, "senderPrivateKey"),
                                              random: storedBytes(pairing, "random"), capability: capability[0])
        try vector.check("pairingID", offer.pairingID)
        #expect(try offer.pairingID != storedBytes(pairing, "pairingID"))
        #expect(try offer.pairingID == storedBytes(pq, "pairingID"))
        let requestNonce = try storedBytes(pairing, "requestNonce")
        let request = try sync.makePairingRequest(commitment: offer.commitment, address: address,
                                                  now: storedNumber(pairing, "requestTime"),
                                                  privateKey: storedBytes(pairing, "recipientPrivateKey"),
                                                  nonce: requestNonce, capability: capability[0])
        try vector.check("requestAAD", Wire.labeled("pairing-request", offer.pairingID, address.bytes))
        try vector.check("requestPlaintext", request.publicKey)
        #expect(try request.publicKey != storedBytes(pq, "requestPlaintext"))
        try vector.check("requestCiphertext", Data(request.message.dropFirst(1 + requestNonce.count)))
        try vector.check("request", request.message)
        try vector.check("requestSHA256", request.requestHash)
        let confirmInput = try Wire.labeled("pairing-confirm", offer.pairingID, address.bytes, request.publicKey)
        try vector.check("confirmationInput", confirmInput)
        try vector.check("confirmationSHA256", sync.crypto.sha256(confirmInput))
        let confirmBits = try sync.confirmationBits(pairingID: offer.pairingID, address: address, publicKey: request.publicKey)
        try vector.check("confirmationBits", confirmBits)
        let confirmCheck = try Wire.labeled("confirm-check", confirmBits)
        try vector.check("confirmationCheckInput", confirmCheck)
        try vector.check("confirmationCheckSHA256", sync.crypto.sha256(confirmCheck))
        try vector.check("confirmation", request.confirmation)
        #expect(try request.confirmation != stored(pq, "confirmation"))
        let info = try Wire.labeled("pairing-seed", offer.pairingID, address.bytes, request.publicKey, offer.publicKey,
                                    request.requestHash)
        try vector.check("info", info)
        try vector.check("aad", Data())
        let skE = try storedBytes(hpke, "ephemeralPrivateKey")
        let kem = try sync.authEncap(recipientPublicKey: request.publicKey, senderPrivateKey: offer.privateKey,
                                     ephemeralPrivateKey: skE)
        try vector.check("enc", kem.enc)
        let schedule = try sync.hpkeKeySchedule(sharedSecret: kem.sharedSecret, info: info)
        let seedPlaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
        let ciphertext = try sync.crypto.gcmSeal(key: schedule.key, nonce: schedule.baseNonce,
                                                 plaintext: seedPlaintext, aad: Data())
        try vector.check("ciphertext", ciphertext)
        try vector.check("sealed", kem.enc + ciphertext)
        let now = try storedNumber(pairing, "approvalTime")
        let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation,
                                                      offer: offer, now: now)
        let responseNonce = try storedBytes(pairing, "responseNonce")
        let response = try sync.makePairingResponse(seed: seed, approval: approval, now: now, nonce: responseNonce,
                                                    ephemeralPrivateKey: skE)
        try vector.check("responseAAD", Wire.labeled("pairing-response", offer.pairingID, address.bytes,
                                                     request.publicKey, request.requestHash))
        try vector.check("responseCiphertext", Data(response.dropFirst(1 + responseNonce.count)))
        try vector.check("response", response)
        #expect(try sync.openPairingResponse(response, request: request, now: storedNumber(pairing, "openTime")) == seed)
    }

    private func checkPairingPQReject(_ vector: VectorSection, sync: YankSync, pairing: [String: String],
                                      pq: [String: String], hpke: [String: String]) throws {
        let address = try SyncServerAddress(stored(pairing, "serverAddress"))
        let pkS = try storedBytes(pairing, "senderPublicKey")
        let pkR = try storedBytes(pairing, "recipientPublicKey")
        let random = try storedBytes(pairing, "random")
        let skS = try storedBytes(pairing, "senderPrivateKey")
        let tampered = try vector.bytes("tamperedCapability")
        try #require(tampered.count == 1 && tampered[0] == 0)
        let commitInput = try Wire.labeled("pairing-commit", pkS, random, tampered)
        try vector.check("tamperedCommitInput", commitInput)
        try vector.check("tamperedCommitSHA256", sync.crypto.sha256(commitInput))
        let classicalOffer = try sync.makePairingOffer(address: address, now: storedNumber(pairing, "offerTime"),
                                                       privateKey: skS, random: random, capability: 0)
        try vector.check("tamperedCommitment", classicalOffer.commitment)
        #expect(try classicalOffer.commitment == storedBytes(pairing, "commitment"))
        #expect(try classicalOffer.commitment != storedBytes(pq, "commitment"))
        let kept = try Wire.labeled("pairing-check", storedBytes(pq, "commitment"), tampered)
        try vector.check("keptCheckInput", kept)
        let keptHash = try sync.crypto.sha256(kept)
        try vector.check("keptCheckSHA256", keptHash)
        #expect(try keptHash != storedBytes(pq, "pairingCheckSHA256"))
        let rawCode = try stored(pq, "pairingCode").replacingOccurrences(of: "-", with: "")
        try #require(rawCode.count == 25)
        var edited = Array(rawCode)
        edited[20] = "0"
        #expect(throws: SyncError.invalidCheckCharacters) { try sync.readPairingCode(String(edited)) }
        let strippedPlain = try Wire.frame([pkR])
        try vector.check("strippedRequestPlaintext", strippedPlain)
        #expect(try strippedPlain != storedBytes(pq, "requestPlaintext"))
        let pairingID = try storedBytes(pq, "pairingID")
        let strippedConfirmation = try Wire.labeled("pairing-confirm-pq", pairingID, address.bytes, pkR)
        try vector.check("strippedConfirmationInput", strippedConfirmation)
        #expect(try strippedConfirmation != storedBytes(pq, "confirmationInput"))
        let capability = try storedBytes(pq, "capability")
        let requestHash = try storedBytes(pq, "requestSHA256")
        let strippedAAD = try Wire.labeled("pairing-hybrid-aad", pairingID, address.bytes, pkR, pkS,
                                           storedBytes(pq, "enc"), requestHash, capability)
        try vector.check("strippedHybridAAD", strippedAAD)
        #expect(throws: SyncError.authenticationFailed) {
            try sync.crypto.gcmOpen(key: storedBytes(pq, "seedKey"), nonce: storedBytes(pq, "seedNonce"),
                                     ciphertext: storedBytes(pq, "seedCiphertext"), aad: strippedAAD)
        }
        let classicalInfo = try Wire.labeled("pairing-seed", pairingID, address.bytes, pkR, pkS, requestHash)
        try vector.check("classicalInfo", classicalInfo)
        let classicalSealed = try sync.hpkeSeal(storedBytes(pq, "seedPlaintext"), recipientPublicKey: pkR,
                                                senderPrivateKey: skS, info: classicalInfo, aad: Data(),
                                                ephemeralPrivateKey: storedBytes(hpke, "ephemeralPrivateKey"))
        try vector.check("classicalSealed", classicalSealed)
        #expect(classicalSealed.count < 32 + 1088)
        #expect(throws: SyncError.invalidLength) {
            try sync.mlkemDecapsulate(seed: storedBytes(pq, "mlkemSeed"), ciphertext: Data(classicalSealed.dropFirst(32)))
        }
        #expect(throws: SyncError.authenticationFailed) {
            try sync.crypto.gcmOpen(key: storedBytes(pq, "seedKey"), nonce: storedBytes(pq, "seedNonce"),
                                     ciphertext: Data(classicalSealed.dropFirst(32)), aad: storedBytes(pq, "hybridAAD"))
        }
        let responseAAD = try Wire.labeled("pairing-response", pairingID, address.bytes, pkR, requestHash)
        try vector.check("classicalResponseAAD", responseAAD)
        let responseNonce = try storedBytes(pairing, "responseNonce")
        let classicalResponse = try sync.sealPairingEnvelope(Wire.frame([pkS, random, classicalSealed]),
                                                             key: storedBytes(pq, "responseKey"), nonce: responseNonce,
                                                             aad: responseAAD)
        try vector.check("classicalResponse", classicalResponse)
        let hybridOffer = try sync.makePairingOffer(address: address, now: storedNumber(pairing, "offerTime"),
                                                    privateKey: skS, random: random, capability: 1)
        let hybridRequest = try sync.makePairingRequest(commitment: hybridOffer.commitment, address: address,
                                                        now: storedNumber(pairing, "requestTime"),
                                                        privateKey: storedBytes(pairing, "recipientPrivateKey"),
                                                        nonce: storedBytes(pairing, "requestNonce"), capability: 1,
                                                        mlkemSeed: storedBytes(pq, "mlkemSeed"))
        #expect(throws: SyncError.senderKeyMismatch) {
            try sync.openPairingResponse(classicalResponse, request: hybridRequest, now: storedNumber(pairing, "openTime"))
        }
    }

    private func checkInboxPQ(_ vector: VectorSection, sync: YankSync, seed: Data) throws {
        let keys = try sync.accountKeys(seed: seed)
        let itemID = try vector.bytes("itemID")
        try vector.check("inboxKeyInfo", Wire.labeled("inbox-key"))
        try vector.check("xwingSeedInfo", Wire.labeled("inbox-xwing-seed"))
        try vector.check("inboxScalar", keys.inboxKey)
        let xwingSeed = try sync.inboxXWingSeed(seed: seed)
        try vector.check("xwingSeed", xwingSeed)
        try vector.check("inboxPublic", sync.crypto.x25519PublicKey(privateKey: keys.inboxKey))
        try vector.check("xwingPublic", sync.xwingPublicKey(seed: xwingSeed))
        try vector.check("record", sync.inboxKeyRecord(keys))
        let info = try Wire.labeled("inbox-pq", keys.accountID, itemID)
        try vector.check("info", info)
        try vector.check("aad", Data())
        let padded = try YankSync.padRecord(Data(vector.text("json").utf8))
        try vector.check("padded", padded)
        let opened = try sync.openXWing(seed: xwingSeed, info: info, encapsulated: vector.bytes("enc"),
                                        ciphertext: vector.bytes("ciphertext"))
        #expect(opened == padded)
    }

    private func stored(_ fields: [String: String], _ name: String) throws -> String {
        try #require(fields[name], "Missing vector field \(name)")
    }

    private func storedBytes(_ fields: [String: String], _ name: String) throws -> Data {
        try hex(stored(fields, name))
    }

    private func storedNumber(_ fields: [String: String], _ name: String) throws -> UInt64 {
        let bytes = try storedBytes(fields, name)
        try #require(bytes.count == 8)
        return Wire.readInteger(bytes, as: UInt64.self)
    }

    private func checkMaterial(_ vector: VectorSection, sync: YankSync, key: Data, salt: Data, info: Data) throws {
        let prk = try sync.crypto.hkdfExtract(salt: salt, ikm: key)
        try vector.check("prk", prk)
        let material = try sync.sealingMaterial(key: key, salt: salt, info: info)
        try vector.check("okm", material.key + material.nonce)
        try vector.check("key", material.key)
        try vector.check("nonce", material.nonce)
    }
}

private func checkLibraryVectors(_ fixtures: [String: [String: String]], sync: YankSync,
                                 crypto: any SyncPrimitives, owner: AccountKeys) throws {
    let pin = VectorSection(fixtures["library_pin", default: [:]])
    let rotation = VectorSection(fixtures["library_rotation", default: [:]])
    let box = VectorSection(fixtures["library_key", default: [:]])
    let activation = VectorSection(fixtures["library_activation", default: [:]])
    let meta = VectorSection(fixtures["library_meta", default: [:]])
    let snippet = VectorSection(fixtures["library_snippet", default: [:]])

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
    for section in [pin, rotation, box, activation, meta, snippet] { section.checkAllFieldsUsed() }
}

private func checkLibraryHPKE(_ vector: VectorSection, sync: YankSync, crypto: any SyncPrimitives, sender: AccountKeys,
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

private func checkLibraryAEAD(_ vector: VectorSection, sync: YankSync, crypto: any SyncPrimitives, json: String,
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

extension SharedVectorsTests {
    @Test func libraryHistoryCountsOnlyActivatedRotations() throws {
        let start = LibraryMembership(name: "Shared", owner: Wire.hex(Data(count: 16)), key: Data(count: 32),
                                      epoch: 1, r: Data(count: 32), ownerKey: Data(count: 32))
        let first = VerifiedLibraryHistory.Rotation(checkpoint: .init(epoch: 2, r: "first"), parentR: start.r)
        let branch = VerifiedLibraryHistory.Rotation(checkpoint: .init(epoch: 2, r: "branch"), parentR: start.r)
        let later = VerifiedLibraryHistory.Rotation(checkpoint: .init(epoch: 3, r: "later"), parentR: first.checkpoint.r)
        let key = Data(repeating: 1, count: 32)
        var history = VerifiedLibraryHistory(boxes: [first: key, branch: key, later: key])

        #expect(try history.walk(from: start).isEmpty)
        history.activations.insert(later)
        #expect(throws: SyncAccountError.libraryHistoryConflict) { try history.walk(from: start) }
        history.activations.insert(first)
        #expect(try history.walk(from: start) == [first, later])
        history.activations.insert(branch)
        #expect(throws: SyncAccountError.libraryHistoryConflict) { try history.walk(from: start) }
    }

    @Test func libraryRecordKeepsConflictingClaimsTombstonedUntilTheNextCheckpoint() throws {
        let owner = Wire.hex(Data(count: 16))
        let r = Data(count: 32)
        var first = LibraryMembership(name: "Shared", owner: owner, key: Data(count: 32), epoch: 1,
                                      r: r, ownerKey: Data(count: 32))
        var second = first
        let firstAccount = Wire.hex(Data(repeating: 1, count: 16))
        let secondAccount = Wire.hex(Data(repeating: 2, count: 16))
        let pin = Wire.base64URL(Data(repeating: 3, count: 32))
        let inviteID = Wire.hex(Data(repeating: 4, count: 16))
        let secret = Wire.base64URL(Data(repeating: 5, count: 32))
        let baseInvite = LibraryMembership.Invite(s: secret, epoch: 1, r: first.r, expiresAt: 123)
        var firstInvite = baseInvite
        firstInvite.proof = .init(accountId: firstAccount, record: "first", tag: pin)
        var secondInvite = baseInvite
        secondInvite.proof = .init(accountId: secondAccount, record: "second", tag: pin)
        secondInvite.retired = true
        first.pins = [firstAccount: pin]
        first.invites = [inviteID: firstInvite]
        second.pins = [secondAccount: pin]
        second.invites = [inviteID: secondInvite]

        var merged = try first.merging(second)
        #expect(merged == (try second.merging(first)))
        #expect(merged.pins == nil)
        #expect(merged.tombstones == Set([firstAccount, secondAccount]))
        #expect(merged.invites?[inviteID]?.proof == nil)
        #expect(merged.invites?[inviteID]?.retired == true)
        #expect(merged.invites?[inviteID]?.conflict == true)
        #expect(try merged.merging(first) == merged)
        let nextR = Wire.base64URL(Data(repeating: 6, count: 32))
        merged.finalize(.init(epoch: 2, r: nextR), key: r, pins: nil)
        let afterRotation = try merged.merging(first)
        #expect(afterRotation.tombstones == nil)
        #expect(afterRotation.pins == nil)
        #expect(afterRotation.invites == nil)
        #expect(try JSONDecoder().decode(LibraryMembership.self, from: afterRotation.encoded()) == afterRotation)
    }
}
