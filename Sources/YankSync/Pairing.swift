// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct PairingOffer: Sendable {
    public let code: String
    public let pairingID: Data
    public let expires: UInt64
    let address: SyncServerAddress
    let privateKey: Data
    @_spi(SelfTest) public let publicKey: Data
    let random: Data
    @_spi(SelfTest) public let commitment: Data
    @_spi(SelfTest) public let keys: PairingKeys
    @_spi(SelfTest) public let capability: UInt8
}

public struct PairingRequest: Sendable {
    public let pairingID: Data
    public let message: Data
    /// The 12 characters a person types on the other device. Empty in pairing 2, which has none.
    public let confirmation: String
    public let requestHash: Data
    public let expires: UInt64
    let address: SyncServerAddress
    let privateKey: Data
    @_spi(SelfTest) public let publicKey: Data
    let commitment: Data
    let keys: PairingKeys
    let capability: UInt8
    let mlkemSeed: Data
    @_spi(SelfTest) public let mlkemPublicKey: Data
}

public struct ApprovedPairingRequest: Sendable {
    public let requestHash: Data
    let recipientPublicKey: Data
    let mlkemPublicKey: Data
    let offer: PairingOffer
}

@_spi(SelfTest) public struct PairingKeys: Sendable {
    let id: Data
    @_spi(SelfTest) public let request: Data
    @_spi(SelfTest) public let response: Data
}

public extension YankSync {
    /// `pairing2` makes a code for pairing 2, where nothing is typed. Without it the code is for pairing 1 and
    /// the other device shows a 12-character confirmation that a person types here.
    func makePairingOffer(address: SyncServerAddress, now: UInt64,
                          pairing2: Bool = false) throws(SyncError) -> PairingOffer {
        let capability = (pairing2 ? Self.pairing2Capability : 0)
            | (PostQuantum.mlkemWorks ? PostQuantum.hybridCapability : 0)
        return try makePairingOffer(address: address, now: now, privateKey: crypto.x25519PrivateKey(),
                                     random: crypto.randomBytes(count: Wire.idSize), capability: capability)
    }

    func makePairingRequest(code: String, address: SyncServerAddress, now: UInt64) throws(SyncError) -> PairingRequest {
        let parsed = try parsePairingCode(code)
        let mlkemSeed = try mlkemSeedForRequest(capability: parsed.capability)
        return try makePairingRequest(commitment: parsed.commitment, address: address, now: now,
                                      privateKey: crypto.x25519PrivateKey(),
                                      nonce: crypto.randomBytes(count: Wire.nonceSize),
                                      capability: parsed.capability, mlkemSeed: mlkemSeed)
    }

    func approvePairingRequest(_ messages: [Data], confirmation: String, offer: PairingOffer,
                               now: UInt64) throws(SyncError) -> ApprovedPairingRequest {
        guard now < offer.expires else { throw .expired }
        let confirmed = try readCode(confirmation, characters: 12, checkLabel: "confirm-check", checkCount: 1)
        var selected: Data?
        var publicKey = Data()
        var mlkemPublicKey = Data()
        var sawAuthenticatedRequest = false
        var sawAuthenticationFailure = false

        for message in messages where message.first == Wire.version {
            let opened: (publicKey: Data, mlkem: Data)
            do {
                opened = try openPairingRequest(message, offer: offer)
            } catch SyncError.authenticationFailed {
                sawAuthenticationFailure = true
                continue
            } catch SyncError.invalidLength, SyncError.invalidFraming, SyncError.invalidPayload {
                continue
            } catch { throw error }
            sawAuthenticatedRequest = true
            let hash = try confirmationBits(pairingID: offer.pairingID, address: offer.address,
                                            publicKey: opened.publicKey, mlkemPublicKey: opened.mlkem)
            guard hash == confirmed else { continue }
            if let selected, selected != message { throw .ambiguousConfirmation }
            selected = message
            publicKey = opened.publicKey
            mlkemPublicKey = opened.mlkem
        }

        guard let selected else {
            throw sawAuthenticationFailure && !sawAuthenticatedRequest ? .wrongCode : .wrongConfirmation
        }
        return try ApprovedPairingRequest(requestHash: crypto.sha256(selected), recipientPublicKey: publicKey,
                                          mlkemPublicKey: mlkemPublicKey, offer: offer)
    }

    func makePairingResponse(seed: Data, approval: ApprovedPairingRequest, now: UInt64) throws(SyncError) -> Data {
        guard now < approval.offer.expires else { throw .expired }
        return try makePairingResponse(seed: seed, approval: approval, now: now,
                                       nonce: crypto.randomBytes(count: Wire.nonceSize))
    }

    func openPairingResponse(_ message: Data, request: PairingRequest, now: UInt64) throws(SyncError) -> Data {
        guard now < request.expires else { throw .expired }
        let aad = try Wire.labeled("pairing-response", request.pairingID, request.address.bytes,
                                   request.publicKey, request.requestHash)
        let payload: Data
        do {
            payload = try openPairingEnvelope(message, key: request.keys.response, aad: aad)
        } catch SyncError.authenticationFailed {
            throw .responseMismatch
        } catch { throw error }
        if request.mlkemPublicKey.isEmpty {
            return try openClassicalPairingSeed(payload, request: request, now: now)
        }
        return try openHybridPairingSeed(payload, request: request, now: now)
    }
}

extension YankSync {
    /// Capability bit of a pairing code whose device speaks pairing 2: no typed confirmation, a keyed
    /// acknowledgement and six check digits instead. Bit 0 is the hybrid bit.
    static let pairing2Capability: UInt8 = 2
    /// Capability bit of a pairing 2 code that the new device shows and an existing device scans. The new device
    /// is then the one that made the code, and the existing device sends the seed. Always set with `pairing2Capability`.
    static let browserDirectionCapability: UInt8 = 4
    static let supportedCapabilities: UInt8 = pairing2Capability | browserDirectionCapability | PostQuantum.hybridCapability

    static func isHybrid(_ capability: UInt8) -> Bool {
        capability & PostQuantum.hybridCapability != 0
    }

    private static let pairingLifetime: UInt64 = 10 * 60
    /// What a seal adds to the key chain it carries: framing, the expiry and the tag, and the encapsulated keys.
    private static let seedFramingSize = 4 + 4 + MemoryLayout<UInt64>.size + Wire.tagSize
    private static let classicalSealOverhead = Wire.keySize + seedFramingSize
    private static let hybridSealOverhead = Wire.keySize + PostQuantum.mlkemCiphertextSize + seedFramingSize
    private static let classicalRequestSize = 1 + Wire.nonceSize + Wire.keySize + Wire.tagSize
    private static let hybridRequestPlainSize = 4 + Wire.keySize + 4 + PostQuantum.mlkemPublicSize
    private static let hybridRequestSize = 1 + Wire.nonceSize + hybridRequestPlainSize + Wire.tagSize

    @_spi(SelfTest) public func pairingPRK(_ commitment: Data) throws(SyncError) -> Data {
        try crypto.hkdfExtract(salt: Data("yank-sync/1/pairing".utf8), ikm: commitment)
    }

    func pairingKeys(_ commitment: Data) throws(SyncError) -> PairingKeys {
        let prk = try pairingPRK(commitment)
        return try PairingKeys(
            id: crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-id"), count: Wire.idSize),
            request: crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-request-key"), count: Wire.keySize),
            response: crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-response-key"), count: Wire.keySize)
        )
    }

    func pairingCommitment(publicKey: Data, random: Data, capability: UInt8) throws(SyncError) -> Data {
        let hash = try crypto.sha256(Wire.labeled("pairing-commit", publicKey, random, Data([capability])))
        return Code.pack(Code.digits(hash, count: 20))
    }

    @_spi(SelfTest) public func confirmationBits(pairingID: Data, address: SyncServerAddress,
                                                 publicKey: Data) throws(SyncError) -> Data {
        try confirmationBits(pairingID: pairingID, address: address, publicKey: publicKey, mlkemPublicKey: Data())
    }

    @_spi(SelfTest) public func confirmationBits(pairingID: Data, address: SyncServerAddress, publicKey: Data,
                                                mlkemPublicKey: Data) throws(SyncError) -> Data {
        let input: Data
        if mlkemPublicKey.isEmpty {
            input = try Wire.labeled("pairing-confirm", pairingID, address.bytes, publicKey)
        } else {
            input = try Wire.labeled("pairing-confirm-pq", pairingID, address.bytes, publicKey, mlkemPublicKey)
        }
        return try Code.pack(Code.digits(crypto.sha256(input), count: 12))
    }

    func parsePairingCode(_ code: String) throws(SyncError) -> (commitment: Data, capability: UInt8) {
        let digits = try Code.read(code, count: 25)
        let commitment = Code.pack(digits.prefix(20))
        let capability = digits[20]
        guard capability <= Self.supportedCapabilities,
              capability & Self.browserDirectionCapability == 0 || capability & Self.pairing2Capability != 0
        else { throw .invalidCode }
        let hash = try crypto.sha256(Wire.labeled("pairing-check", commitment, Data([capability])))
        guard digits.suffix(4).elementsEqual(Code.digits(hash, count: 4)) else { throw .invalidCheckCharacters }
        return (commitment, capability)
    }

    @_spi(SelfTest) public func readPairingCode(_ code: String) throws(SyncError) -> Data {
        try parsePairingCode(code).commitment
    }

    @_spi(SelfTest) public func makePairingOffer(address: SyncServerAddress, now: UInt64, privateKey: Data,
                                                 random: Data, capability: UInt8 = 0) throws(SyncError) -> PairingOffer {
        guard random.count == Wire.idSize else { throw .invalidLength }
        guard capability <= Self.supportedCapabilities else { throw .invalidCode }
        let publicKey = try crypto.x25519PublicKey(privateKey: privateKey)
        let commitment = try pairingCommitment(publicKey: publicKey, random: random, capability: capability)
        let keys = try pairingKeys(commitment)
        let code = try pairingCode(commitment, capability: capability)
        return try PairingOffer(code: code, pairingID: keys.id, expires: pairingDeadline(now), address: address,
                                privateKey: privateKey, publicKey: publicKey, random: random,
                                commitment: commitment, keys: keys, capability: capability)
    }

    @_spi(SelfTest) public func makePairingRequest(commitment: Data, address: SyncServerAddress, now: UInt64,
                                                   privateKey: Data, nonce: Data, capability: UInt8 = 0,
                                                   mlkemSeed: Data = Data()) throws(SyncError) -> PairingRequest {
        guard capability <= Self.supportedCapabilities else { throw .invalidCode }
        let keys = try pairingKeys(commitment)
        let publicKey = try crypto.x25519PublicKey(privateKey: privateKey)
        let mlkemPublicKey = try mlkemPublicKey(seed: mlkemSeed, capability: capability)
        let message = try sealPairingRequest(publicKey: publicKey, mlkemPublicKey: mlkemPublicKey,
                                             keys: keys, address: address, nonce: nonce)
        let bits = try confirmationBits(pairingID: keys.id, address: address, publicKey: publicKey,
                                        mlkemPublicKey: mlkemPublicKey)
        let confirmation = try checkedCode(bits, characters: 12, checkLabel: "confirm-check", checkCount: 1)
        return try PairingRequest(pairingID: keys.id, message: message, confirmation: confirmation,
                                  requestHash: crypto.sha256(message), expires: pairingDeadline(now), address: address,
                              privateKey: privateKey, publicKey: publicKey, commitment: commitment, keys: keys,
                              capability: capability, mlkemSeed: mlkemSeed, mlkemPublicKey: mlkemPublicKey)
    }

    @_spi(SelfTest) public func makePairingResponse(seed: Data, approval: ApprovedPairingRequest, now: UInt64,
                                                    nonce: Data, ephemeralPrivateKey: Data? = nil) throws(SyncError) -> Data {
        let offer = approval.offer
        guard now < offer.expires else { throw .expired }
        guard Wire.isKeyChainSize(seed.count) else { throw .invalidLength }
        let recipient = approval.recipientPublicKey
        let sealed: Data
        if approval.mlkemPublicKey.isEmpty {
            let info = try Wire.labeled("pairing-seed", offer.pairingID, offer.address.bytes, recipient,
                                        offer.publicKey, approval.requestHash)
            let plaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
            sealed = try hpkeSeal(plaintext, recipientPublicKey: recipient, senderPrivateKey: offer.privateKey,
                                  info: info, aad: Data(), ephemeralPrivateKey: ephemeralPrivateKey)
        } else {
            sealed = try sealHybridPairing(seed: seed, approval: approval)
        }
        let payload = try Wire.frame([offer.publicKey, offer.random, sealed])
        let aad = try Wire.labeled("pairing-response", offer.pairingID, offer.address.bytes, recipient,
                                   approval.requestHash)
        return try sealPairingEnvelope(payload, key: offer.keys.response, nonce: nonce, aad: aad)
    }

    @_spi(SelfTest) public func sealPairingEnvelope(_ bytes: Data, key: Data, nonce: Data, aad: Data) throws(SyncError) -> Data {
        try Data([Wire.version]) + nonce + crypto.gcmSeal(key: key, nonce: nonce, plaintext: bytes, aad: aad)
    }

    @_spi(SelfTest) public func openPairingEnvelope(_ message: Data, key: Data, aad: Data) throws(SyncError) -> Data {
        try Wire.checkVersion(message)
        guard message.count >= 1 + Wire.nonceSize + Wire.tagSize else { throw .invalidLength }
        let body = message.dropFirst()
        return try crypto.gcmOpen(key: key, nonce: Data(body.prefix(Wire.nonceSize)),
                                  ciphertext: Data(body.dropFirst(Wire.nonceSize)), aad: aad)
    }

    @_spi(SelfTest) public func mlkemPublicKey(seed: Data) throws(SyncError) -> Data {
        try PostQuantum.mlkemPublicKey(seed: seed)
    }

    @_spi(SelfTest) public func mlkemDecapsulate(seed: Data, ciphertext: Data) throws(SyncError) -> Data {
        try PostQuantum.mlkemDecapsulate(seed: seed, ciphertext: ciphertext)
    }

    @_spi(SelfTest) public func pairingExporter(recipientPrivateKey: Data, senderPublicKey: Data,
                                                encapsulated: Data, info: Data) throws(SyncError) -> Data {
        try PostQuantum.authenticatedExporter(recipientPrivateKey: recipientPrivateKey, senderPublicKey: senderPublicKey,
                                              encapsulated: encapsulated, info: info)
    }

    @_spi(SelfTest) public func xwingPublicKey(seed: Data) throws(SyncError) -> Data {
        try PostQuantum.xwingPublicKey(seed: seed)
    }

    @_spi(SelfTest) public func openXWing(seed: Data, info: Data, encapsulated: Data, ciphertext: Data) throws(SyncError) -> Data {
        try PostQuantum.openXWing(seed: seed, info: info, encapsulated: encapsulated, ciphertext: ciphertext)
    }

    func pairingDeadline(_ now: UInt64) throws(SyncError) -> UInt64 {
        let (deadline, overflow) = now.addingReportingOverflow(Self.pairingLifetime)
        guard !overflow else { throw .invalidExpiry }
        return deadline
    }

    private func pairingCode(_ commitment: Data, capability: UInt8) throws(SyncError) -> String {
        let hash = try crypto.sha256(Wire.labeled("pairing-check", commitment, Data([capability])))
        let letters = Code.encode(commitment, count: 20) + [try Code.character(capability)] + Code.encode(hash, count: 4)
        return Code.grouped(letters)
    }

    func mlkemSeedForRequest(capability: UInt8) throws(SyncError) -> Data {
        guard Self.isHybrid(capability), PostQuantum.mlkemWorks else { return Data() }
        return try PostQuantum.generateMLKEMSeed()
    }

    func mlkemPublicKey(seed: Data, capability: UInt8) throws(SyncError) -> Data {
        guard !seed.isEmpty else { return Data() }
        guard Self.isHybrid(capability) else { throw .invalidPayload }
        return try PostQuantum.mlkemPublicKey(seed: seed)
    }

    private func sealPairingRequest(publicKey: Data, mlkemPublicKey: Data, keys: PairingKeys,
                                    address: SyncServerAddress, nonce: Data) throws(SyncError) -> Data {
        if mlkemPublicKey.isEmpty {
            let aad = try Wire.labeled("pairing-request", keys.id, address.bytes)
            return try sealPairingEnvelope(publicKey, key: keys.request, nonce: nonce, aad: aad)
        }
        let plaintext = try Wire.frame([publicKey, mlkemPublicKey])
        let aad = try Wire.labeled("pairing-request-pq", keys.id, address.bytes)
        return try sealPairingEnvelope(plaintext, key: keys.request, nonce: nonce, aad: aad)
    }

    private func openPairingRequest(_ message: Data, offer: PairingOffer) throws(SyncError) -> (publicKey: Data, mlkem: Data) {
        if message.count == Self.classicalRequestSize {
            let aad = try Wire.labeled("pairing-request", offer.pairingID, offer.address.bytes)
            let publicKey = try openPairingEnvelope(message, key: offer.keys.request, aad: aad)
            guard publicKey.count == Wire.keySize else { throw .invalidLength }
            return (publicKey, Data())
        }
        guard message.count == Self.hybridRequestSize else { throw .invalidLength }
        guard Self.isHybrid(offer.capability), PostQuantum.mlkemWorks else { throw .invalidPayload }
        let aad = try Wire.labeled("pairing-request-pq", offer.pairingID, offer.address.bytes)
        let plaintext = try openPairingEnvelope(message, key: offer.keys.request, aad: aad)
        let fields = try Wire.fields(plaintext, sizes: Wire.keySize, PostQuantum.mlkemPublicSize)
        return (fields[0], fields[1])
    }

    private func openClassicalPairingSeed(_ payload: Data, request: PairingRequest, now: UInt64) throws(SyncError) -> Data {
        let fields = try Self.readFrame(payload, count: 3)
        guard fields[0].count == Wire.keySize, fields[1].count == Wire.idSize,
              Wire.isKeyChainSize(fields[2].count - Self.classicalSealOverhead) else { throw .invalidFraming }
        let sender = fields[0]
        guard try pairingCommitment(publicKey: sender, random: fields[1], capability: request.capability) == request.commitment else {
            throw .senderKeyMismatch
        }
        let info = try Wire.labeled("pairing-seed", request.pairingID, request.address.bytes, request.publicKey,
                                    sender, request.requestHash)
        let plaintext: Data
        do {
            plaintext = try hpkeOpen(fields[2], recipientPrivateKey: request.privateKey, senderPublicKey: sender,
                                     info: info, aad: Data())
        } catch SyncError.authenticationFailed {
            throw .senderKeyMismatch
        } catch SyncError.invalidPublicKey {
            throw .senderKeyMismatch
        } catch { throw error }
        return try seedFromPlaintext(plaintext, now: now)
    }

    private func openHybridPairingSeed(_ payload: Data, request: PairingRequest, now: UInt64) throws(SyncError) -> Data {
        let fields: [Data]
        do {
            fields = try Self.readFrame(payload, count: 3)
            guard fields[0].count == Wire.keySize, fields[1].count == Wire.idSize,
                  Wire.isKeyChainSize(fields[2].count - Self.hybridSealOverhead) else { throw SyncError.invalidFraming }
        } catch {
            throw .senderKeyMismatch
        }
        let sender = fields[0]
        guard try pairingCommitment(publicKey: sender, random: fields[1], capability: request.capability) == request.commitment else {
            throw .senderKeyMismatch
        }
        let sealed = fields[2]
        let enc = Data(sealed.prefix(Wire.keySize))
        let mlkemCiphertext = Data(sealed.dropFirst(Wire.keySize).prefix(PostQuantum.mlkemCiphertextSize))
        let seedCiphertext = Data(sealed.dropFirst(Wire.keySize + PostQuantum.mlkemCiphertextSize))
        let info = try Wire.labeled("pairing-pq", request.pairingID, request.address.bytes, request.publicKey,
                                    sender, request.mlkemPublicKey, request.requestHash)
        let exporter: Data
        let shared: Data
        do {
            exporter = try PostQuantum.authenticatedExporter(recipientPrivateKey: request.privateKey,
                                                            senderPublicKey: sender, encapsulated: enc, info: info)
            shared = try PostQuantum.mlkemDecapsulate(seed: request.mlkemSeed, ciphertext: mlkemCiphertext)
        } catch {
            throw .senderKeyMismatch
        }
        let aad = try Wire.labeled("pairing-hybrid-aad", request.pairingID, request.address.bytes, request.publicKey,
                                   sender, request.mlkemPublicKey, mlkemCiphertext, enc, request.requestHash,
                                   Data([request.capability]))
        let material = try hybridSeedMaterial(exporter: exporter, mlkemShared: shared)
        let plaintext: Data
        do {
            plaintext = try crypto.gcmOpen(key: material.key, nonce: material.nonce, ciphertext: seedCiphertext, aad: aad)
        } catch {
            throw .senderKeyMismatch
        }
        return try seedFromPlaintext(plaintext, now: now)
    }

    private func sealHybridPairing(seed: Data, approval: ApprovedPairingRequest) throws(SyncError) -> Data {
        guard Self.isHybrid(approval.offer.capability), PostQuantum.mlkemWorks else {
            throw .cryptographicFailure
        }
        let offer = approval.offer
        let recipient = approval.recipientPublicKey
        let info = try Wire.labeled("pairing-pq", offer.pairingID, offer.address.bytes, recipient, offer.publicKey,
                                    approval.mlkemPublicKey, approval.requestHash)
        let exported: (enc: Data, exporter: Data)
        let encapsulated: (shared: Data, ciphertext: Data)
        do {
            exported = try PostQuantum.authenticatedExport(recipientPublicKey: recipient,
                                                          senderPrivateKey: offer.privateKey, info: info)
            encapsulated = try PostQuantum.mlkemEncapsulate(publicKey: approval.mlkemPublicKey)
        } catch {
            throw .cryptographicFailure
        }
        let aad = try Wire.labeled("pairing-hybrid-aad", offer.pairingID, offer.address.bytes, recipient, offer.publicKey,
                                   approval.mlkemPublicKey, encapsulated.ciphertext, exported.enc, approval.requestHash,
                                   Data([offer.capability]))
        let material = try hybridSeedMaterial(exporter: exported.exporter, mlkemShared: encapsulated.shared)
        let plaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
        let seedCiphertext = try crypto.gcmSeal(key: material.key, nonce: material.nonce, plaintext: plaintext, aad: aad)
        return exported.enc + encapsulated.ciphertext + seedCiphertext
    }

    private func hybridSeedMaterial(exporter: Data, mlkemShared: Data) throws(SyncError) -> (key: Data, nonce: Data) {
        let prk = try crypto.hkdfExtract(salt: Data("yank-sync/1/pairing-hybrid".utf8), ikm: exporter + mlkemShared)
        let okm = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-seed-key"), count: Wire.keySize + Wire.nonceSize)
        return (Data(okm.prefix(Wire.keySize)), Data(okm.dropFirst(Wire.keySize)))
    }

    private func seedFromPlaintext(_ plaintext: Data, now: UInt64) throws(SyncError) -> Data {
        let seedAndExpiry = try Self.readFrame(plaintext, count: 2)
        guard Wire.isKeyChainSize(seedAndExpiry[0].count), seedAndExpiry[1].count == MemoryLayout<UInt64>.size
        else { throw .invalidFraming }
        guard now < Wire.readInteger(seedAndExpiry[1], as: UInt64.self) else { throw .expired }
        return seedAndExpiry[0]
    }
}
