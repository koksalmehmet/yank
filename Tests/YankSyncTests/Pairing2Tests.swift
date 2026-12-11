// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Testing
@_spi(SelfTest) @testable import YankSync

@Suite(.enabled(if: TestBackend.primitives != nil))
struct Pairing2Tests {
    private let thumbprint = Data(repeating: 7, count: 32)
    private let wrapKey = Data(repeating: 9, count: 32)

    @Test func hostAndGuestShowTheSameDigits() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let address = try SyncServerAddress("https://sync.example")
        let offer = try sync.makePairingOffer(address: address, now: 1000, pairing2: true)
        #expect(try sync.isPairing2Code(offer.code))
        let profile = try SyncDeviceProfile(name: "Pixel", platform: .android)
        let request = try sync.makePairing2Request(code: offer.code, address: address, now: 1010, profile: profile,
                                                   thumbprint: thumbprint, wrapKey: wrapKey)
        #expect(request.isPairing2)
        #expect(request.confirmation.isEmpty)

        let hellos = try sync.pairingHellos([request.message, Data([1, 2, 3])], offer: offer, now: 1020)
        #expect(hellos.map(\.name) == ["Pixel"])
        #expect(hellos.map(\.platform) == [.android])
        #expect(hellos.map(\.thumbprint) == [thumbprint])
        #expect(hellos.map(\.wrapKey) == [wrapKey])

        let ack = try sync.makePairingAck(for: hellos[0], offer: offer, now: 1030)
        let check = try #require(try sync.openPairingAck([ack.message], request: request, now: 1040))
        #expect(check == ack.check)
        #expect(check.digits.count == 6)
        #expect(check.digits.allSatisfy { $0.isNumber })

        let seed = Data(repeating: 0xa5, count: 20)
        let response = try sync.makePairingResponse(seed: seed, approval: ack.approval, now: 1050)
        #expect(try sync.openPairingResponse(response, request: request, now: 1060) == seed)
        #expect(throws: SyncError.responseMismatch) {
            try sync.openPairingResponse(ack.message, request: request, now: 1060)
        }
        #expect(try sync.openPairingAck([response], request: request, now: 1060) == nil)
    }

    @Test func aRequestUnderAnotherCodeAndAnAckFromAnotherHostAreIgnored() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let address = try SyncServerAddress("https://sync.example")
        let offer = try sync.makePairingOffer(address: address, now: 1000, pairing2: true)
        let other = try sync.makePairingOffer(address: address, now: 1000, pairing2: true)
        let profile = try SyncDeviceProfile(name: "Pixel", platform: .android)
        let request = try sync.makePairing2Request(code: offer.code, address: address, now: 1010, profile: profile,
                                                   thumbprint: thumbprint, wrapKey: wrapKey)
        let stranger = try sync.makePairing2Request(code: other.code, address: address, now: 1010, profile: profile,
                                                    thumbprint: thumbprint, wrapKey: wrapKey)
        #expect(try sync.pairingHellos([stranger.message], offer: offer, now: 1020).isEmpty)

        let hello = try #require(try sync.pairingHellos([stranger.message], offer: other, now: 1020).first)
        let foreignAck = try sync.makePairingAck(for: hello, offer: other, now: 1030)
        #expect(try sync.openPairingAck([foreignAck.message], request: request, now: 1040) == nil)
    }

    @Test func anExistingDeviceCanScanTheCodeOfANewDevice() throws {
        let sync = YankSync(primitives: try #require(TestBackend.primitives))
        let address = try SyncServerAddress("https://sync.example")
        let browserKey = try sync.crypto.x25519PrivateKey()
        let browserPublic = try sync.crypto.x25519PublicKey(privateKey: browserKey)
        let random = try sync.crypto.randomBytes(count: Wire.idSize)
        let shown = try sync.makePairingOffer(address: address, now: 1000, privateKey: browserKey, random: random,
                                              capability: 6)
        let scanner = try sync.makeScannerOffer(code: shown.code, address: address, now: 1005)
        #expect(scanner.pairingID == shown.pairingID)
        #expect(throws: SyncError.invalidCode) {
            try sync.makePairing2Request(code: shown.code, address: address, now: 1005,
                                         profile: SyncDeviceProfile(name: "Pixel", platform: .android), thumbprint: Data(count: 32), wrapKey: Data(count: 32))
        }

        func hello(publicKey: Data, random: Data) throws -> Data {
            let plaintext = try Wire.frame([publicKey, Data(), Data(repeating: 7, count: 32), Data("web".utf8),
                                            Data("Firefox".utf8), Data(repeating: 9, count: 32), random])
            let aad = try Wire.labeled("pairing-hello", scanner.pairingID, address.bytes)
            return try sync.sealPairingEnvelope(plaintext, key: scanner.keys.request,
                                                nonce: sync.crypto.randomBytes(count: Wire.nonceSize), aad: aad)
        }
        let genuine = try hello(publicKey: browserPublic, random: random)
        let forgedKey = try sync.crypto.x25519PublicKey(privateKey: sync.crypto.x25519PrivateKey())
        let forged = try hello(publicKey: forgedKey, random: random)
        let hellos = try sync.pairingHellos([forged, genuine], offer: scanner, now: 1010)
        #expect(hellos.map(\.name) == ["Firefox"])
        #expect(hellos.map(\.platform) == [.web])
        #expect(hellos.map(\.publicKey) == [browserPublic])
        _ = try sync.makePairingAck(for: hellos[0], offer: scanner, now: 1020)
    }

    @Test func linksCarryTheServerAndTheCode() throws {
        let address = try SyncServerAddress("https://sync.example")
        let link = SyncPairingLink(address: address, code: "ABCD-EFGH")
        #expect(link.url == "https://sync.example/pair#ABCD-EFGH")
        #expect(SyncPairingLink(parsing: " \(link.url)\n") == link)
        #expect(SyncPairingLink(parsing: "https://sync.example/other#ABCD-EFGH") == nil)
        #expect(SyncPairingLink(parsing: "https://sync.example/pair") == nil)
    }

    @Test func inviteLinksCarryTheTokenAndHeaders() throws {
        let address = try SyncServerAddress("https://sync.example")
        let json = #"{"v":1,"t":"tok-123","w":"https://web.example","h":{"X-Gate":"key"}}"#
        let link = try #require(SyncInviteLink(parsing: "https://sync.example/invite#" + Wire.base64URL(Data(json.utf8))))
        #expect(link.address == address)
        #expect(link.token == "tok-123")
        #expect(link.webClientAddress == "https://web.example")
        #expect(link.headers.map(\.name) == ["X-Gate"])
        let future = #"{"v":2,"t":"tok-123"}"#
        #expect(SyncInviteLink(parsing: "https://sync.example/invite#" + Wire.base64URL(Data(future.utf8))) == nil)
    }
}
