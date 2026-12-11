// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct SyncInboxAttachment: Sendable {
    public let name: String
    public let mime: String
    public let data: Data

    public init(name: String, mime: String, data: Data) {
        self.name = name
        self.mime = mime
        self.data = data
    }
}

public struct SyncInboxText: Sendable {
    public let id: Data
    public let text: String
    public let title: String?
    public let sender: String?
    public let source: String
    public let kind: String
    public let receivedAt: Date
    public let attachments: [SyncInboxAttachment]
    /// "page" or "note" when the sender asked for the item to be saved to the library instead of kept as a clip.
    public let save: String?

    public init(id: Data, text: String, title: String? = nil, sender: String? = nil,
                source: String, kind: String = "webhook", receivedAt: Date,
                attachments: [SyncInboxAttachment] = [], save: String? = nil) {
        self.id = id
        self.text = text
        self.title = title
        self.sender = sender
        self.source = source
        self.kind = kind
        self.receivedAt = receivedAt
        self.attachments = attachments
        self.save = save
    }
}

public struct SyncInboxClip: Sendable {
    public let id: Data?
    public let item: Data
    public let textFile: Data?
    public let imageFile: Data?
    /// Where the record lives: a clip by default, or a saved page or note.
    public let collection: RecordCollection

    public init(id: Data? = nil, item: Data, textFile: Data?, imageFile: Data? = nil,
                collection: RecordCollection = .clips) {
        self.id = id
        self.item = item
        self.textFile = textFile
        self.imageFile = imageFile
        self.collection = collection
    }
}

public protocol SyncInboxClipMaking: Sendable {
    func makeClip(_ item: SyncInboxText) async throws(SyncError) -> SyncInboxClip
    /// The records one inbox item becomes. None means the item is already here and is only removed from the inbox.
    func makeClips(_ item: SyncInboxText) async throws(SyncError) -> [SyncInboxClip]
}

public extension SyncInboxClipMaking {
    func makeClips(_ item: SyncInboxText) async throws(SyncError) -> [SyncInboxClip] {
        [try await makeClip(item)]
    }
}

struct InboxPlaintext: Sendable {
    let text: String
    let title: String?
    let sender: String?
    let source: String
    let kind: String
    let receivedAt: Date
    let attachments: [SyncInboxAttachment]
    let save: String?
}

struct InboxKeyRecord: Equatable, Sendable {
    let x25519PublicKey: Data
    let xwingPublicKey: Data

    var hasXWing: Bool { xwingPublicKey.count == PostQuantum.xwingPublicSize }

    static func parse(_ record: Data) throws(SyncError) -> InboxKeyRecord {
        let base = record.startIndex
        let header = 1 + Wire.keySize + 2
        guard record.count >= header + 2, record[base] == Wire.version else { throw .invalidPayload }
        let x25519 = Data(record[(base + 1)..<(base + 1 + Wire.keySize)])
        let lengthAt = base + 1 + Wire.keySize
        let length = Wire.readInteger(Data(record[lengthAt..<(lengthAt + 2)]), as: UInt16.self)
        guard length == 0 || length == UInt16(PostQuantum.xwingPublicSize) else { throw .invalidPayload }
        let keyStart = base + header
        let keyEnd = keyStart + Int(length)
        guard record.endIndex >= keyEnd + 2 else { throw .invalidPayload }
        let xwing = Data(record[keyStart..<keyEnd])
        if length != 0 && PostQuantum.xwingWorks {
            guard PostQuantum.xwingPublicKeyParses(xwing) else { throw .invalidPublicKey }
        }
        let extensions = Wire.readInteger(Data(record[keyEnd..<(keyEnd + 2)]), as: UInt16.self)
        guard extensions == 0, record.endIndex == keyEnd + 2 else { throw .invalidPayload }
        return InboxKeyRecord(x25519PublicKey: x25519, xwingPublicKey: xwing)
    }
}

public extension YankSync {
    static let sendKeyPrefix = "yank-send-key-1:"
    static let sendKeyV2Prefix = "yank-send-key-2:"

    static func inboxAttachmentID(itemID: Data, index: Int) throws(SyncError) -> Data {
        guard itemID.count == Wire.idSize, index >= 0 else { throw .invalidLength }
        let input = try Wire.labeled("inbox-attachment", itemID, Wire.integer(UInt64(index)))
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: input).prefix(Wire.idSize))
        #else
        throw .cryptographicFailure
        #endif
    }

    static func makeSendKey(
        server: SyncServerAddress,
        accountID: Data,
        token: String,
        name: String,
        kind: SyncInboxTokenKind,
        inboxPublicKey: Data
    ) throws(SyncError) -> String {
        guard kind == .webhook || kind == .agent,
              accountID.count == Wire.idSize,
              inboxPublicKey.count == Wire.keySize,
              Wire.readBase64URL(token, count: Wire.keySize) != nil,
              validInboxName(name) else {
            throw .invalidPayload
        }
        let payload = SendKeyBody(
            server: server.text,
            account: Wire.hex(accountID),
            token: token,
            name: name,
            kind: kind.rawValue,
            inboxKey: Wire.base64URL(inboxPublicKey)
        )
        let json: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            json = try encoder.encode(payload)
        } catch {
            throw .invalidPayload
        }
        return Self.sendKeyPrefix + Wire.base64URL(json)
    }

    static func makeSendKeyV2(
        server: SyncServerAddress,
        accountID: Data,
        token: String,
        name: String,
        kind: SyncInboxTokenKind,
        inboxRecord: Data
    ) throws(SyncError) -> String {
        let parsed = try InboxKeyRecord.parse(inboxRecord)
        guard parsed.hasXWing,
              kind == .webhook || kind == .agent,
              accountID.count == Wire.idSize,
              Wire.readBase64URL(token, count: Wire.keySize) != nil,
              validInboxName(name) else {
            throw .invalidPayload
        }
        let payload = SendKeyV2Body(
            server: server.text,
            account: Wire.hex(accountID),
            token: token,
            name: name,
            kind: kind.rawValue,
            inboxRecord: Wire.base64URL(inboxRecord)
        )
        let json: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            json = try encoder.encode(payload)
        } catch {
            throw .invalidPayload
        }
        return Self.sendKeyV2Prefix + Wire.base64URL(json)
    }

    @_spi(SelfTest) func inboxKeyRecord(_ keys: AccountKeys) throws(SyncError) -> Data {
        let x25519 = try crypto.x25519PublicKey(privateKey: keys.inboxKey)
        var record = Data([Wire.version])
        record.append(x25519)
        if PostQuantum.xwingWorks {
            let xwing = try PostQuantum.xwingPublicKey(seed: keys.xwingSeed)
            record.append(contentsOf: Wire.integer(UInt16(xwing.count)))
            record.append(xwing)
        } else {
            record.append(contentsOf: Wire.integer(UInt16(0)))
        }
        record.append(contentsOf: Wire.integer(UInt16(0)))
        return record
    }
}

extension YankSync {
    func openInbox(privateKey: Data, xwingSeed: Data, accountID: Data, itemID: Data, encapsulated: Data,
                   ciphertext: Data, listedSource: String? = nil, listedKind: String? = nil) throws(SyncError) -> InboxPlaintext {
        guard accountID.count == Wire.idSize, itemID.count == Wire.idSize else { throw .invalidLength }
        let padded: Data
        switch encapsulated.count {
        case Wire.keySize:
            let info = try Wire.labeled("inbox", accountID, itemID)
            padded = try openInboxMessage(privateKey: privateKey, info: info, encapsulated: encapsulated,
                                          ciphertext: ciphertext)
        case PostQuantum.xwingEncapsulatedSize:
            let info = try Wire.labeled("inbox-pq", accountID, itemID)
            padded = try PostQuantum.openXWing(seed: xwingSeed, info: info, encapsulated: encapsulated,
                                               ciphertext: ciphertext)
        default:
            throw .invalidPayload
        }
        let json = try Self.unpadRecord(padded)
        return try Self.inboxPlaintext(json, listedSource: listedSource, listedKind: listedKind)
    }

    func sealShare(_ json: Data, id: Data, key: Data) throws(SyncError) -> Data {
        guard id.count == Wire.idSize, key.count == Wire.keySize else { throw .invalidLength }
        let material = try sealingMaterial(key: key, salt: Data(count: Wire.keySize), info: Wire.labeled("share", id))
        let aad = try Wire.labeled("share-aad", Wire.integer(UInt64(Wire.version)), id)
        let sealed = try crypto.gcmSeal(key: material.key, nonce: material.nonce,
                                        plaintext: Self.padRecord(json), aad: aad)
        return Data([Wire.version]) + sealed
    }

    func openShare(_ ciphertext: Data, id: Data, key: Data) throws(SyncError) -> Data {
        guard id.count == Wire.idSize, key.count == Wire.keySize else { throw .invalidLength }
        try Wire.checkVersion(ciphertext)
        let material = try sealingMaterial(key: key, salt: Data(count: Wire.keySize), info: Wire.labeled("share", id))
        let aad = try Wire.labeled("share-aad", Wire.integer(UInt64(Wire.version)), id)
        let padded = try crypto.gcmOpen(
            key: material.key, nonce: material.nonce, ciphertext: Data(ciphertext.dropFirst()), aad: aad
        )
        return try Self.unpadRecord(padded)
    }
}

extension YankSync {
    fileprivate static let inboxTextLimit = 1 << 20
    fileprivate static let inboxTitleLimit = 1024
    fileprivate static let inboxNameLimit = 64
    fileprivate static let inboxSenderLimit = 256
    fileprivate static let inboxAttachmentLimit = 32

    fileprivate static func inboxPlaintext(
        _ json: Data, listedSource: String?, listedKind: String?
    ) throws(SyncError) -> InboxPlaintext {
        let body: InboxBody
        do { body = try JSONDecoder().decode(InboxBody.self, from: json) }
        catch { throw .invalidPayload }
        let effectiveKind: String
        let effectiveSource: String
        switch (listedSource, listedKind) {
        case let (source?, kind?):
            effectiveSource = source
            effectiveKind = kind
        case (nil, nil):
            guard let sealedSource = body.source, let sealedKind = body.kind else {
                throw .invalidPayload
            }
            effectiveSource = sealedSource
            effectiveKind = sealedKind
        default:
            throw .invalidPayload
        }
        let isEmail = effectiveKind == "email"
        guard body.v == Int(Wire.version),
              body.text.utf8.count <= inboxTextLimit,
              validInboxName(effectiveSource),
              effectiveKind == "webhook" || effectiveKind == "agent" || isEmail,
              (body.title?.utf8.count ?? 0) <= inboxTitleLimit,
              (body.sender?.utf8.count ?? 0) <= inboxSenderLimit,
              body.receivedAt >= 0, body.receivedAt <= Int64.max / 1000,
              body.save == nil || (effectiveKind == "webhook" && (body.save == "page" || body.save == "note"))
        else { throw .invalidPayload }
        var attachments: [SyncInboxAttachment] = []
        if let rawAttachments = body.attachments {
            let allowed = isEmail ? inboxAttachmentLimit : (body.save == "page" ? 1 : 0)
            guard rawAttachments.count <= allowed else { throw .invalidPayload }
            for entry in rawAttachments {
                guard !entry.name.isEmpty, !entry.mime.isEmpty,
                      let data = Wire.readBase64URL(entry.data), !data.isEmpty
                else { throw .invalidPayload }
                attachments.append(SyncInboxAttachment(name: entry.name, mime: entry.mime, data: data))
            }
        }
        if !isEmail {
            guard !body.text.isEmpty else { throw .invalidPayload }
        } else {
            guard !body.text.isEmpty || !(body.title ?? "").isEmpty || !attachments.isEmpty else {
                throw .invalidPayload
            }
        }
        return InboxPlaintext(
            text: body.text,
            title: body.title,
            sender: isEmail ? body.sender : nil,
            source: effectiveSource,
            kind: effectiveKind,
            receivedAt: Date(timeIntervalSince1970: Double(body.receivedAt)),
            attachments: attachments,
            save: body.save
        )
    }

    static func validInboxName(_ name: String) -> Bool {
        guard (1...inboxNameLimit).contains(name.utf8.count) else { return false }
        return name.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }

    func openInboxMessage(privateKey: Data, info: Data, encapsulated: Data,
                          ciphertext: Data) throws(SyncError) -> Data {
        #if canImport(CryptoKit)
        guard privateKey.count == Wire.keySize, encapsulated.count == Wire.keySize, !ciphertext.isEmpty
        else { throw .invalidLength }
        do {
            let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                               encapsulatedKey: encapsulated)
            return try recipient.open(ciphertext, authenticating: Data())
        } catch {
            throw .cryptographicFailure
        }
        #else
        guard privateKey.count == Wire.keySize, encapsulated.count == Wire.keySize, !ciphertext.isEmpty,
              !info.isEmpty else { throw .invalidLength }
        throw .cryptographicFailure
        #endif
    }

    func sealBaseHPKE(publicKey: Data, info: Data, plaintext: Data) throws(SyncError) -> (enc: Data, ciphertext: Data) {
        #if canImport(CryptoKit)
        guard publicKey.count == Wire.keySize, !plaintext.isEmpty else { throw .invalidLength }
        do {
            let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let suite = HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)
            var sender = try HPKE.Sender(recipientKey: key, ciphersuite: suite, info: info)
            let ciphertext = try sender.seal(plaintext, authenticating: Data())
            return (sender.encapsulatedKey, ciphertext)
        } catch {
            throw .cryptographicFailure
        }
        #else
        guard publicKey.count == Wire.keySize, !plaintext.isEmpty, !info.isEmpty else { throw .invalidLength }
        throw .cryptographicFailure
        #endif
    }
}

private struct SendKeyBody: Encodable {
    let server: String
    let account: String
    let token: String
    let name: String
    let kind: String
    let inboxKey: String
}

private struct SendKeyV2Body: Encodable {
    let server: String
    let account: String
    let token: String
    let name: String
    let kind: String
    let inboxRecord: String
}

private struct InboxAttachmentBody: Decodable {
    let name: String
    let mime: String
    let data: String
}

private struct InboxBody: Decodable {
    let v: Int
    let text: String
    let title: String?
    let sender: String?
    let source: String?
    let kind: String?
    let receivedAt: Int64
    let attachments: [InboxAttachmentBody]?
    let save: String?
}
