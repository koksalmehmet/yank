// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The six digits both devices show during pairing 2. Only a device that completed the key
/// exchange with the other one can compute them.
public struct SyncPairingCheck: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let digits: String
    public var display: String { "\(digits.prefix(3)) \(digits.suffix(3))" }
    public var description: String { "SyncPairingCheck" }
    public var debugDescription: String { description }
}

/// A device that asked to join through this offer, as the person adding it sees it.
public struct SyncPairingCandidate: Equatable, Identifiable, Sendable {
    public let id: Data
    public let name: String
    public let platform: SyncDevicePlatform
}

/// A pairing link opens the app that scans or receives it: `<server address>/pair#<code>`.
/// The code stays after the `#`, so no server or proxy ever receives it.
public struct SyncPairingLink: Equatable, Sendable {
    public static let path = "/pair"

    public let address: SyncServerAddress
    public let code: String

    public init(address: SyncServerAddress, code: String) {
        self.address = address
        self.code = code
    }

    public var url: String { address.text + Self.path + "#" + code }

    public init?(parsing text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.path == Self.path, let code = components.fragment, !code.isEmpty,
              let scheme = components.scheme, let host = components.host,
              components.user == nil, components.password == nil, components.query == nil
        else { return nil }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        let port = components.port.map { ":\($0)" } ?? ""
        guard let address = try? SyncServerAddress("\(scheme)://\(bracketed)\(port)") else { return nil }
        self.init(address: address, code: code)
    }
}

struct PairingHello: Sendable {
    let message: Data
    let requestHash: Data
    let publicKey: Data
    let mlkemPublicKey: Data
    let thumbprint: Data
    /// The device's long-term key for receiving a new account key (see `wrapKeyPair`).
    let wrapKey: Data
    let name: String
    let platform: SyncDevicePlatform

    var candidate: SyncPairingCandidate { SyncPairingCandidate(id: requestHash, name: name, platform: platform) }
}

struct PairingAck: Sendable {
    let message: Data
    let check: SyncPairingCheck
    let approval: ApprovedPairingRequest
}

extension PairingRequest {
    /// Whether this request belongs to pairing 2, which has no typed confirmation.
    var isPairing2: Bool { capability & YankSync.pairing2Capability != 0 }
}

extension YankSync {
    private static let helloFieldCount = 6
    private static let browserHelloFieldCount = 7
    private static let maxPlatformBytes = 32
    private static let checkDigitCount = 6
    private static let checkModulus: UInt32 = 1_000_000

    func isPairing2Code(_ code: String) throws(SyncError) -> Bool {
        try parsePairingCode(code).capability & Self.pairing2Capability != 0
    }

    /// The guest's first message: its fresh keys, the key of its device connection, its name and platform,
    /// and its wrap key.
    func makePairing2Request(code: String, address: SyncServerAddress, now: UInt64, profile: SyncDeviceProfile,
                             thumbprint: Data, wrapKey: Data) throws(SyncError) -> PairingRequest {
        let parsed = try parsePairingCode(code)
        guard parsed.capability & Self.pairing2Capability != 0,
              parsed.capability & Self.browserDirectionCapability == 0 else { throw .invalidCode }
        let platform = Data(profile.platform.rawValue.utf8)
        guard thumbprint.count == Wire.keySize, wrapKey.count == Wire.keySize, validDeviceName(profile.name),
              (1...Self.maxPlatformBytes).contains(platform.count) else { throw .invalidPayload }
        let keys = try pairingKeys(parsed.commitment)
        let privateKey = try crypto.x25519PrivateKey()
        let publicKey = try crypto.x25519PublicKey(privateKey: privateKey)
        let mlkemSeed = try mlkemSeedForRequest(capability: parsed.capability)
        let hybridKey = try mlkemPublicKey(seed: mlkemSeed, capability: parsed.capability)
        let plaintext = try Wire.frame([publicKey, hybridKey, thumbprint, platform, Data(profile.name.utf8), wrapKey])
        let aad = try Wire.labeled("pairing-hello", keys.id, address.bytes)
        let message = try sealPairingEnvelope(plaintext, key: keys.request,
                                              nonce: crypto.randomBytes(count: Wire.nonceSize), aad: aad)
        return try PairingRequest(pairingID: keys.id, message: message, confirmation: "",
                                  requestHash: crypto.sha256(message), expires: pairingDeadline(now), address: address,
                                  privateKey: privateKey, publicKey: publicKey, commitment: parsed.commitment, keys: keys,
                                  capability: parsed.capability, mlkemSeed: mlkemSeed, mlkemPublicKey: hybridKey)
    }

    /// The offer of the existing device that scanned a code a new device shows (`browserDirectionCapability`).
    /// Its key pair is fresh and its random bytes are not part of the code, which commits to the new device's key.
    func makeScannerOffer(code: String, address: SyncServerAddress, now: UInt64) throws(SyncError) -> PairingOffer {
        let parsed = try parsePairingCode(code)
        guard parsed.capability & Self.browserDirectionCapability != 0 else { throw .invalidCode }
        let keys = try pairingKeys(parsed.commitment)
        let privateKey = try crypto.x25519PrivateKey()
        return try PairingOffer(code: code, pairingID: keys.id, expires: pairingDeadline(now), address: address,
                                privateKey: privateKey, publicKey: crypto.x25519PublicKey(privateKey: privateKey),
                                random: crypto.randomBytes(count: Wire.idSize), commitment: parsed.commitment,
                                keys: keys, capability: parsed.capability)
    }

    /// Every authentic request in the mailbox. Messages that were not sealed under this offer's code are skipped.
    func pairingHellos(_ messages: [Data], offer: PairingOffer, now: UInt64) throws(SyncError) -> [PairingHello] {
        guard now < offer.expires else { throw .expired }
        var seen = Set<Data>()
        var hellos: [PairingHello] = []
        for message in messages where message.first == Wire.version {
            let hello: PairingHello
            do {
                hello = try openPairingHello(message, offer: offer)
            } catch SyncError.authenticationFailed, SyncError.invalidLength, SyncError.invalidFraming, SyncError.invalidPayload {
                continue
            } catch { throw error }
            if seen.insert(hello.requestHash).inserted { hellos.append(hello) }
        }
        return hellos
    }

    /// The host's answer to the one request the person picked. Its keyed proof shows the guest that the
    /// host holds the key the code names; the six digits come from the same key exchange.
    func makePairingAck(for hello: PairingHello, offer: PairingOffer, now: UInt64) throws(SyncError) -> PairingAck {
        guard now < offer.expires else { throw .expired }
        let secret = try crypto.x25519SharedSecret(privateKey: offer.privateKey, publicKey: hello.publicKey)
        let transcript = try pairingTranscript(pairingID: offer.pairingID, address: offer.address,
                                               hostPublicKey: offer.publicKey, guestPublicKey: hello.publicKey,
                                               mlkemPublicKey: hello.mlkemPublicKey, requestHash: hello.requestHash,
                                               capability: offer.capability)
        let proof = try pairingProof(secret: secret, transcript: transcript)
        let payload = try Wire.frame([offer.publicKey, offer.random, proof.mac])
        let aad = try Wire.labeled("pairing-ack", offer.pairingID, offer.address.bytes, hello.requestHash)
        let message = try sealPairingEnvelope(payload, key: pairingAckKey(offer.commitment),
                                              nonce: crypto.randomBytes(count: Wire.nonceSize), aad: aad)
        let approval = ApprovedPairingRequest(requestHash: hello.requestHash, recipientPublicKey: hello.publicKey,
                                              mlkemPublicKey: hello.mlkemPublicKey, offer: offer)
        return PairingAck(message: message, check: proof.check, approval: approval)
    }

    /// The six digits for the guest once the host's answer to its request has arrived and proves the
    /// host's key. Nil while no answer for this request is in the mailbox.
    func openPairingAck(_ messages: [Data], request: PairingRequest, now: UInt64) throws(SyncError) -> SyncPairingCheck? {
        guard now < request.expires else { throw .expired }
        let key = try pairingAckKey(request.commitment)
        let aad = try Wire.labeled("pairing-ack", request.pairingID, request.address.bytes, request.requestHash)
        for message in messages where message.first == Wire.version {
            let payload: Data
            do {
                payload = try openPairingEnvelope(message, key: key, aad: aad)
            } catch SyncError.authenticationFailed, SyncError.invalidLength {
                continue
            } catch { throw error }
            let fields = try Wire.fields(payload, sizes: Wire.keySize, Wire.idSize, Wire.keySize)
            guard try pairingCommitment(publicKey: fields[0], random: fields[1], capability: request.capability)
                    == request.commitment else { throw .senderKeyMismatch }
            let secret = try crypto.x25519SharedSecret(privateKey: request.privateKey, publicKey: fields[0])
            let transcript = try pairingTranscript(pairingID: request.pairingID, address: request.address,
                                                   hostPublicKey: fields[0], guestPublicKey: request.publicKey,
                                                   mlkemPublicKey: request.mlkemPublicKey,
                                                   requestHash: request.requestHash, capability: request.capability)
            let proof = try pairingProof(secret: secret, transcript: transcript)
            guard Self.sameBytes(proof.mac, fields[2]) else { throw .senderKeyMismatch }
            return proof.check
        }
        return nil
    }

    private func openPairingHello(_ message: Data, offer: PairingOffer) throws(SyncError) -> PairingHello {
        let aad = try Wire.labeled("pairing-hello", offer.pairingID, offer.address.bytes)
        let plaintext = try openPairingEnvelope(message, key: offer.keys.request, aad: aad)
        let fromScannedCode = offer.capability & Self.browserDirectionCapability != 0
        let fields = try Self.readFrame(plaintext, count: fromScannedCode ? Self.browserHelloFieldCount : Self.helloFieldCount)
        if fromScannedCode {
            guard fields[6].count == Wire.idSize,
                  try pairingCommitment(publicKey: fields[0], random: fields[6], capability: offer.capability)
                    == offer.commitment else { throw .invalidPayload }
        }
        let hybridKey = fields[1]
        guard fields[0].count == Wire.keySize, fields[2].count == Wire.keySize, fields[5].count == Wire.keySize,
              hybridKey.isEmpty || (hybridKey.count == PostQuantum.mlkemPublicSize && Self.isHybrid(offer.capability)
                                    && PostQuantum.mlkemWorks),
              (1...Self.maxPlatformBytes).contains(fields[3].count),
              let platform = String(data: fields[3], encoding: .utf8),
              let name = String(data: fields[4], encoding: .utf8), validDeviceName(name)
        else { throw .invalidPayload }
        return try PairingHello(message: message, requestHash: crypto.sha256(message), publicKey: fields[0],
                                mlkemPublicKey: hybridKey, thumbprint: fields[2], wrapKey: fields[5], name: name,
                                platform: SyncDevicePlatform(rawValue: platform))
    }

    private func pairingTranscript(pairingID: Data, address: SyncServerAddress, hostPublicKey: Data,
                                   guestPublicKey: Data, mlkemPublicKey: Data, requestHash: Data,
                                   capability: UInt8) throws(SyncError) -> Data {
        try Wire.labeled("pairing-transcript", pairingID, address.bytes, hostPublicKey, guestPublicKey,
                         mlkemPublicKey, requestHash, Data([capability]))
    }

    /// The key that seals the host's answer. It is separate from the request key and the seed key, so each
    /// key of a pairing seals one kind of message.
    private func pairingAckKey(_ commitment: Data) throws(SyncError) -> Data {
        try crypto.hkdfExpand(prk: pairingPRK(commitment), info: Wire.labeled("pairing-ack-envelope-key"),
                              count: Wire.keySize)
    }

    private func pairingProof(secret: Data, transcript: Data) throws(SyncError) -> (mac: Data, check: SyncPairingCheck) {
        let prk = try crypto.hkdfExtract(salt: Data("yank-sync/1/pairing-ack".utf8), ikm: secret)
        let macKey = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-ack-key", transcript), count: Wire.keySize)
        let mac = try crypto.hkdfExtract(salt: macKey, ikm: Wire.labeled("pairing-ack-mac", transcript))
        let checkBytes = try crypto.hkdfExpand(prk: prk, info: Wire.labeled("pairing-check-digits", transcript),
                                               count: MemoryLayout<UInt32>.size)
        let number = String(Wire.readInteger(checkBytes, as: UInt32.self) % Self.checkModulus)
        let digits = String(repeating: "0", count: Self.checkDigitCount - number.count) + number
        return (mac, SyncPairingCheck(digits: digits))
    }

    static func sameBytes(_ left: Data, _ right: Data) -> Bool {
        left.count == right.count && zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func readFrame(_ bytes: Data, count: Int) throws(SyncError) -> [Data] {
        var remainder = bytes[...]
        var fields: [Data] = []
        for _ in 0..<count {
            guard remainder.count >= MemoryLayout<UInt32>.size else { throw .invalidFraming }
            let length = Int(Wire.readInteger(remainder.prefix(MemoryLayout<UInt32>.size), as: UInt32.self))
            remainder = remainder.dropFirst(MemoryLayout<UInt32>.size)
            guard remainder.count >= length else { throw .invalidFraming }
            fields.append(Data(remainder.prefix(length)))
            remainder = remainder.dropFirst(length)
        }
        guard remainder.isEmpty else { throw .invalidFraming }
        return fields
    }
}
