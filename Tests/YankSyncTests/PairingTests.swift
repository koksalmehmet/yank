// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct PairingTests {
    @Test func recoveryCodeReading() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let seed = try hex("0040ff030405060708090a0b0c0d0e0f10111213")
        let code = try sync.recoveryKey(seed: seed)
        let aliases = code.lowercased()
            .replacingOccurrences(of: "0", with: "o")
            .replacingOccurrences(of: "1", with: "l")
            .replacingOccurrences(of: "-", with: " \n")
        #expect(code.contains("0"))
        #expect(code.contains("1"))
        #expect(try sync.readRecoveryKey(aliases) == seed)
        #expect(try sync.readRecoveryKey(aliases.replacingOccurrences(of: "l", with: "I")) == seed)
        #expect(throws: SyncError.invalidCheckCharacters) {
            try sync.readRecoveryKey("2" + code.dropFirst())
        }
        #expect(throws: SyncError.invalidCodeLength) { try sync.readRecoveryKey(String(code.dropLast())) }
        #expect(throws: SyncError.invalidCode) { try sync.readRecoveryKey("U" + code.dropFirst()) }
        #expect(throws: SyncError.invalidLength) { try sync.recoveryKey(seed: Data(count: 19)) }
        #expect(try sync.makeSeed().count == 20)
        #expect(try sync.makeDeviceID().count == 16)
    }

    @Test func pairingRoundTripAndTypedRejections() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let address = try SyncServerAddress("https://sync.example")
        let offer = try classicalOffer(sync, address: address, now: 1000)
        let retryOffer = try classicalOffer(sync, address: address, now: 1000)
        let request = try sync.makePairingRequest(code: offer.code.lowercased(), address: address, now: 1010)
        let other = try sync.makePairingRequest(code: offer.code, address: address, now: 1010)
        let wrongCode = try sync.makePairingRequest(code: retryOffer.code, address: address, now: 1010)
        let seed = Data(repeating: 0xa5, count: 20)
        #expect(offer.pairingID == request.pairingID)
        #expect(throws: SyncError.invalidCheckCharacters) {
            let replacement = offer.code.last == "0" ? "1" : "0"
            return try sync.makePairingRequest(code: offer.code.dropLast() + replacement, address: address, now: 1010)
        }
        #expect(throws: SyncError.wrongCode) {
            try sync.approvePairingRequest([wrongCode.message], confirmation: wrongCode.confirmation, offer: offer, now: 1020)
        }
        #expect(throws: SyncError.wrongConfirmation) {
            try sync.approvePairingRequest([other.message], confirmation: request.confirmation, offer: offer, now: 1020)
        }
        #expect(throws: SyncError.invalidCheckCharacters) {
            let replacement = request.confirmation.last == "0" ? "1" : "0"
            return try sync.approvePairingRequest([request.message], confirmation: request.confirmation.dropLast() + replacement,
                                                  offer: offer, now: 1020)
        }

        let approval = try sync.approvePairingRequest([wrongCode.message, other.message, request.message, request.message],
                                                       confirmation: request.confirmation, offer: offer, now: 1020)
        #expect(approval.requestHash == request.requestHash)
        let response = try sync.makePairingResponse(seed: seed, approval: approval, now: 1020)
        #expect(try sync.openPairingResponse(response, request: request, now: 1599) == seed)
        #expect(throws: SyncError.expired) { try sync.openPairingResponse(response, request: request, now: 1600) }
        #expect(throws: SyncError.expired) { try sync.openPairingResponse(response, request: request, now: 1610) }
        #expect(throws: SyncError.expired) { try sync.makePairingResponse(seed: seed, approval: approval, now: 1600) }
        #expect(throws: SyncError.expired) {
            try sync.approvePairingRequest([request.message], confirmation: request.confirmation, offer: offer, now: 1600)
        }
        #expect(throws: SyncError.invalidVersion) {
            try sync.openPairingResponse(Data([2]) + response.dropFirst(), request: request, now: 1030)
        }
        #expect(throws: SyncError.responseMismatch) { try sync.openPairingResponse(response, request: other, now: 1030) }

        let repeated = try sync.makePairingRequest(commitment: request.commitment, address: address, now: 1010,
                                                  privateKey: request.privateKey, nonce: Data(count: 12))
        #expect(repeated.confirmation == request.confirmation)
        #expect(repeated.requestHash != request.requestHash)
        #expect(throws: SyncError.responseMismatch) { try sync.openPairingResponse(response, request: repeated, now: 1030) }
        #expect(throws: SyncError.ambiguousConfirmation) {
            try sync.approvePairingRequest([request.message, repeated.message], confirmation: request.confirmation,
                                           offer: offer, now: 1020)
        }

        let aad = try Wire.labeled("pairing-response", offer.pairingID, address.bytes, request.publicKey, request.requestHash)
        let payload = try sync.openPairingEnvelope(response, key: offer.keys.response, aad: aad)
        let fields = try Wire.fields(payload, sizes: 32, 16, 84)
        let substitute = try Wire.frame([retryOffer.publicKey, offer.random, fields[2]])
        let substituted = try sync.sealPairingEnvelope(substitute, key: offer.keys.response,
                                                       nonce: sync.crypto.randomBytes(count: 12), aad: aad)
        #expect(throws: SyncError.senderKeyMismatch) {
            try sync.openPairingResponse(substituted, request: request, now: 1030)
        }

        let info = try Wire.labeled("pairing-seed", offer.pairingID, address.bytes, request.publicKey,
                                    offer.publicKey, request.requestHash)
        let plaintext = try Wire.frame([seed, Wire.integer(offer.expires)])
        let wrongSender = try sync.hpkeSeal(plaintext, recipientPublicKey: request.publicKey,
                                            senderPrivateKey: retryOffer.privateKey, info: info, aad: Data())
        let forged = try sync.sealPairingEnvelope(Wire.frame([offer.publicKey, offer.random, wrongSender]),
                                                  key: offer.keys.response, nonce: sync.crypto.randomBytes(count: 12), aad: aad)
        #expect(throws: SyncError.senderKeyMismatch) { try sync.openPairingResponse(forged, request: request, now: 1030) }

        let liveOffer = try sync.makePairingOffer(address: address, now: 1000)
        let liveRequest = try sync.makePairingRequest(code: liveOffer.code, address: address, now: 1010)
        let liveApproval = try sync.approvePairingRequest([liveRequest.message], confirmation: liveRequest.confirmation,
                                                          offer: liveOffer, now: 1020)
        let liveResponse = try sync.makePairingResponse(seed: seed, approval: liveApproval, now: 1020)
        #expect(try sync.openPairingResponse(liveResponse, request: liveRequest, now: 1020) == seed)
    }

    private func classicalOffer(_ sync: YankSync, address: SyncServerAddress, now: UInt64) throws -> PairingOffer {
        try sync.makePairingOffer(address: address, now: now, privateKey: sync.crypto.x25519PrivateKey(),
                                  random: sync.crypto.randomBytes(count: Wire.idSize), capability: 0)
    }

    @Test func everyPairingFrameFieldIsBound() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let address = try SyncServerAddress("https://sync.example:443")
        let offer = try classicalOffer(sync, address: address, now: 1000)
        let request = try sync.makePairingRequest(code: offer.code, address: address, now: 1010)
        let approval = try sync.approvePairingRequest([request.message], confirmation: request.confirmation, offer: offer, now: 1020)
        let response = try sync.makePairingResponse(seed: Data(count: 20), approval: approval, now: 1020)

        try checkFramedChanges([Data("yank-sync/1/pairing-request".utf8), offer.pairingID, address.bytes],
                               error: .authenticationFailed) { aad in
            _ = try sync.openPairingEnvelope(request.message, key: offer.keys.request, aad: aad)
        }
        try checkFramedChanges([Data("yank-sync/1/pairing-response".utf8), offer.pairingID, address.bytes,
                                request.publicKey, request.requestHash], error: .authenticationFailed) { aad in
            _ = try sync.openPairingEnvelope(response, key: offer.keys.response, aad: aad)
        }

        let responseAAD = try Wire.labeled("pairing-response", offer.pairingID, address.bytes,
                                           request.publicKey, request.requestHash)
        let payload = try sync.openPairingEnvelope(response, key: offer.keys.response, aad: responseAAD)
        let sealed = try Wire.fields(payload, sizes: 32, 16, 84)[2]
        try checkFramedChanges([Data("yank-sync/1/pairing-seed".utf8), offer.pairingID, address.bytes,
                                request.publicKey, offer.publicKey, request.requestHash],
                               error: .authenticationFailed) { info in
            _ = try sync.hpkeOpen(sealed, recipientPrivateKey: request.privateKey, senderPublicKey: offer.publicKey,
                                  info: info, aad: Data())
        }
    }
}

struct ServerAddressTests {
    @Test(arguments: [
        [" HTTPS://Sync.Example/ ", "https://sync.example:443"],
        ["https://bücher.example", "https://xn--bcher-kva.example:443"],
        ["https://sync.example:0080", "https://sync.example:80"],
        ["https://[2001:DB8::1]", "https://[2001:db8::1]:443"],
        ["http://localhost:8080", "http://localhost:8080"],
        ["http://127.99.0.1", "http://127.99.0.1:80"],
        ["http://[0:0:0:0:0:0:0:1]:80", "http://[::1]:80"]
    ])
    func canonicalAddress(_ pair: [String]) throws {
        #expect(try SyncServerAddress(pair[0]).bytes == Data(pair[1].utf8))
    }

    @Test(arguments: [
        "sync.example", "ftp://localhost", "http://sync.example", "http://localhost.evil",
        "http://127.0.0.1.evil", "http://127.0.0.1.", "http://localhost.",
        "http://127.01.0.1", "http://127.1", "http://2130706433",
        "http://[::2]", "http://[::ffff:127.0.0.1]", "https://[bad]", "https://[::1%25lo0]",
        "https://sync.example/a", "https://sync.example//", "https://sync.example?",
        "https://sync.example#fragment", "https://me@sync.example", "https://%73ync.example",
        "https://sync.example:0", "https://sync.example:65536", "https://sync.example:+80",
        "https://sync.example:", "https://a..b", "https://sync.example\\evil"
    ])
    func rejectsInvalidAddress(_ text: String) {
        #expect(throws: SyncError.invalidAddress) { try SyncServerAddress(text) }
    }
}
