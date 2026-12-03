// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

private struct LibraryMetaPlain: Codable {
    let v: Int
    let name: String
}

private struct LibraryKeyBoxPlain: Codable {
    let v: Int
    let key: String
    let epoch: UInt64
}

public extension YankSync {
    func makeLibraryID() throws(SyncError) -> Data {
        try crypto.randomBytes(count: Wire.idSize)
    }

    func makeLibraryKey() throws(SyncError) -> Data {
        try crypto.randomBytes(count: Wire.keySize)
    }

    func sealLibraryMeta(name: String, libraryID: Data, epoch: UInt64, key: Data) throws(SyncError) -> SealedSyncRecord {
        guard libraryID.count == Wire.idSize, key.count == Wire.keySize, epoch > 0 else { throw .invalidLength }
        return try sealLibraryMeta(name: name, libraryID: libraryID, epoch: epoch, key: key,
                                   salt: crypto.randomBytes(count: Wire.keySize))
    }

    @_spi(SelfTest) func sealLibraryMeta(name: String, libraryID: Data, epoch: UInt64, key: Data,
                                       salt: Data) throws(SyncError) -> SealedSyncRecord {
        guard libraryID.count == Wire.idSize, epoch > 0 else { throw .invalidLength }
        let nameJSON = try LibraryJSON.encode(name)
        let json = Data("{\"v\":\(Self.libraryFormat),\"name\":".utf8) + nameJSON + Data("}".utf8)
        let info = try Wire.labeled("library-meta", libraryID, Wire.integer(epoch))
        let aad = try Wire.labeled("library-meta-aad", Wire.integer(UInt64(Self.libraryFormat)), libraryID, Wire.integer(epoch), salt)
        let material = try sealingMaterial(key: key, salt: salt, info: info)
        let sealed = try crypto.gcmSeal(key: material.key, nonce: material.nonce, plaintext: Self.padRecord(json), aad: aad)
        return SealedSyncRecord(writeSalt: salt, ciphertext: Data([Self.libraryFormat]) + sealed)
    }

    func openLibraryMeta(_ record: SealedSyncRecord, libraryID: Data, epoch: UInt64, key: Data) throws(SyncError) -> String {
        guard libraryID.count == Wire.idSize, key.count == Wire.keySize, epoch > 0,
              record.writeSalt.count == Wire.keySize else { throw .invalidLength }
        guard record.ciphertext.first == Self.libraryFormat else { throw .invalidVersion }
        let info = try Wire.labeled("library-meta", libraryID, Wire.integer(epoch))
        let aad = try Wire.labeled("library-meta-aad", Wire.integer(UInt64(Self.libraryFormat)), libraryID, Wire.integer(epoch), record.writeSalt)
        let material = try sealingMaterial(key: key, salt: record.writeSalt, info: info)
        let padded = try crypto.gcmOpen(key: material.key, nonce: material.nonce,
                                        ciphertext: Data(record.ciphertext.dropFirst()), aad: aad)
        let json = try Self.unpadRecord(padded)
        let meta: LibraryMetaPlain
        do { meta = try JSONDecoder().decode(LibraryMetaPlain.self, from: json) }
        catch { throw .invalidPayload }
        guard meta.v == Int(Self.libraryFormat), !meta.name.isEmpty else { throw .invalidPayload }
        return meta.name
    }

    func sealLibrarySnippet(_ json: Data, libraryID: Data, epoch: UInt64, snippetID: Data,
                            key: Data) throws(SyncError) -> SealedSyncRecord {
        guard libraryID.count == Wire.idSize, snippetID.count == Wire.idSize,
              key.count == Wire.keySize, epoch > 0 else { throw .invalidLength }
        return try sealLibrarySnippet(json, libraryID: libraryID, epoch: epoch, snippetID: snippetID,
                                      key: key, salt: crypto.randomBytes(count: Wire.keySize))
    }

    @_spi(SelfTest) func sealLibrarySnippet(_ json: Data, libraryID: Data, epoch: UInt64, snippetID: Data,
                                          key: Data, salt: Data) throws(SyncError) -> SealedSyncRecord {
        guard libraryID.count == Wire.idSize, snippetID.count == Wire.idSize, epoch > 0 else {
            throw .invalidLength
        }
        let info = try Wire.labeled("library-snippet", libraryID, Wire.integer(epoch), snippetID)
        let aad = try Wire.labeled("library-snippet-aad", Wire.integer(UInt64(Self.libraryFormat)),
                                   libraryID, Wire.integer(epoch), snippetID, salt)
        let material = try sealingMaterial(key: key, salt: salt, info: info)
        let sealed = try crypto.gcmSeal(key: material.key, nonce: material.nonce, plaintext: Self.padRecord(json), aad: aad)
        return SealedSyncRecord(writeSalt: salt, ciphertext: Data([Self.libraryFormat]) + sealed)
    }

    func openLibrarySnippet(_ record: SealedSyncRecord, libraryID: Data, epoch: UInt64, snippetID: Data,
                            key: Data) throws(SyncError) -> Data {
        guard libraryID.count == Wire.idSize, snippetID.count == Wire.idSize,
              key.count == Wire.keySize, epoch > 0, record.writeSalt.count == Wire.keySize else { throw .invalidLength }
        guard record.ciphertext.first == Self.libraryFormat else { throw .invalidVersion }
        let info = try Wire.labeled("library-snippet", libraryID, Wire.integer(epoch), snippetID)
        let aad = try Wire.labeled("library-snippet-aad", Wire.integer(UInt64(Self.libraryFormat)),
                                   libraryID, Wire.integer(epoch), snippetID, record.writeSalt)
        let material = try sealingMaterial(key: key, salt: record.writeSalt, info: info)
        let padded = try crypto.gcmOpen(key: material.key, nonce: material.nonce,
                                        ciphertext: Data(record.ciphertext.dropFirst()), aad: aad)
        return try Self.unpadRecord(padded)
    }

    static let libraryFormat: UInt8 = 2

    func libraryGenesis(libraryID: Data, ownerID: Data, ownerInboxPublicKey: Data) throws(SyncError) -> Data {
        guard libraryID.count == Wire.idSize, ownerID.count == Wire.idSize,
              ownerInboxPublicKey.count == Wire.keySize else { throw .invalidLength }
        return try crypto.sha256(Wire.labeled("library-genesis", libraryID, ownerID, ownerInboxPublicKey))
    }

    func libraryRotationID(libraryID: Data, epoch: UInt64, parentR: Data, nonce: Data,
                           owner: String, pins: [String: Data]) throws(SyncError) -> Data {
        guard libraryID.count == Wire.idSize, epoch > 1, parentR.count == Wire.keySize,
              nonce.count == Wire.keySize, pins[owner] == nil else { throw .invalidLength }
        var survivors = Data()
        let pairs = pins.merging([owner: Data(count: Wire.keySize)]) { pin, _ in pin }
        for account in pairs.keys.sorted() {
            guard let id = Wire.readHexID(account), let pin = pairs[account],
                  pin.count == Wire.keySize else { throw .invalidLength }
            survivors.append(id)
            survivors.append(pin)
        }
        let info = try Wire.labeled("library-rotation", libraryID, Wire.integer(epoch), parentR, nonce, survivors)
        return try crypto.sha256(info)
    }

    func libraryPinTag(secret: Data, server: String, libraryID: Data, inviteID: Data, epoch: UInt64,
                       accountID: Data, record: Data, r: Data) throws(SyncError) -> Data {
        guard secret.count == Wire.keySize, !server.isEmpty, libraryID.count == Wire.idSize,
              inviteID.count == Wire.idSize, epoch > 0, accountID.count == Wire.idSize,
              r.count == Wire.keySize else { throw .invalidLength }
        _ = try InboxKeyRecord.parse(record)
        let key = try crypto.hkdfExpand(prk: secret, info: Wire.labeled("library-pin-key"), count: Wire.keySize)
        let input = try Wire.labeled("library-pin", Data(server.utf8), libraryID, inviteID, Wire.integer(epoch),
                                     accountID, record, r)
        return try hmacSHA256(key: key, message: input)
    }

    func sealLibraryKeyBox(libraryKey: Data, context: SyncLibraryBoxContext, ownerInboxPrivateKey: Data,
                           memberInboxPublicKey: Data, ephemeralPrivateKey: Data? = nil) throws(SyncError) -> SyncLibraryKeyBox {
        guard libraryKey.count == Wire.keySize else { throw .invalidLength }
        let json = Data("{\"v\":\(Self.libraryFormat),\"key\":\"\(Wire.base64URL(libraryKey))\",\"epoch\":\(context.epoch)}".utf8)
        return try sealLibraryBox(Self.padRecord(json), info: context.info("library-key"),
                                  sender: ownerInboxPrivateKey, recipient: memberInboxPublicKey,
                                  ephemeral: ephemeralPrivateKey)
    }

    func openLibraryKeyBox(_ box: SyncLibraryKeyBox, context: SyncLibraryBoxContext, ownerInboxPublicKey: Data,
                           inboxPrivateKey: Data) throws(SyncError) -> Data {
        let padded = try hpkeOpen(box.bytes(), recipientPrivateKey: inboxPrivateKey,
                                  senderPublicKey: ownerInboxPublicKey, info: context.info("library-key"), aad: Data())
        let json = try Self.unpadRecord(padded)
        let body: LibraryKeyBoxPlain
        do { body = try JSONDecoder().decode(LibraryKeyBoxPlain.self, from: json) }
        catch { throw .invalidPayload }
        guard body.v == Int(Self.libraryFormat), body.epoch == context.epoch,
              let key = Wire.readBase64URL(body.key, count: Wire.keySize) else { throw .invalidPayload }
        return key
    }

    func sealLibraryActivation(context: SyncLibraryBoxContext, ownerInboxPrivateKey: Data,
                               memberInboxPublicKey: Data, ephemeralPrivateKey: Data? = nil) throws(SyncError) -> SyncLibraryKeyBox {
        try sealLibraryBox(Data(), info: context.info("library-activate"), sender: ownerInboxPrivateKey,
                           recipient: memberInboxPublicKey, ephemeral: ephemeralPrivateKey)
    }

    func openLibraryActivation(_ box: SyncLibraryKeyBox, context: SyncLibraryBoxContext,
                               ownerInboxPublicKey: Data, inboxPrivateKey: Data) throws(SyncError) {
        let bytes = try box.bytes()
        guard bytes.count == Wire.keySize + Wire.tagSize else { throw .invalidLength }
        let plain = try hpkeOpen(bytes, recipientPrivateKey: inboxPrivateKey, senderPublicKey: ownerInboxPublicKey,
                                 info: context.info("library-activate"), aad: Data())
        guard plain.isEmpty else { throw .invalidPayload }
    }

    private func sealLibraryBox(_ plaintext: Data, info: Data, sender: Data, recipient: Data,
                                ephemeral: Data?) throws(SyncError) -> SyncLibraryKeyBox {
        let bytes = try hpkeSeal(plaintext, recipientPublicKey: recipient, senderPrivateKey: sender,
                                 info: info, aad: Data(), ephemeralPrivateKey: ephemeral)
        return SyncLibraryKeyBox(enc: Wire.base64URL(Data(bytes.prefix(Wire.keySize))),
                                 ciphertext: Wire.base64URL(Data(bytes.dropFirst(Wire.keySize))))
    }
}

public struct SyncLibraryBoxContext: Sendable {
    public let server: String
    public let libraryID: Data
    public let epoch: UInt64
    public let r: Data
    public let parentR: Data
    public let memberAccountID: Data

    public init(server: String, libraryID: Data, epoch: UInt64, r: Data, parentR: Data, memberAccountID: Data) {
        self.server = server
        self.libraryID = libraryID
        self.epoch = epoch
        self.r = r
        self.parentR = parentR
        self.memberAccountID = memberAccountID
    }

    func info(_ label: String) throws(SyncError) -> Data {
        guard !server.isEmpty, libraryID.count == Wire.idSize, epoch > 1, r.count == Wire.keySize,
              parentR.count == Wire.keySize, r != parentR, memberAccountID.count == Wire.idSize else {
            throw .invalidLength
        }
        return try Wire.labeled(label, Data(server.utf8), libraryID, Wire.integer(epoch), r, parentR, memberAccountID)
    }
}

@_spi(SelfTest) public struct SyncLibraryInviteLink: Sendable, Equatable {
    public let inviteID: Data
    public let libraryID: Data
    public let epoch: UInt64
    public let r: Data
    public let key: Data
    public let secret: Data
    public let ownerInboxPublicKey: Data

    public init(inviteID: Data, libraryID: Data, epoch: UInt64, r: Data, key: Data, secret: Data,
                ownerInboxPublicKey: Data) {
        self.inviteID = inviteID
        self.libraryID = libraryID
        self.epoch = epoch
        self.r = r
        self.key = key
        self.secret = secret
        self.ownerInboxPublicKey = ownerInboxPublicKey
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public func text(server: String) throws(SyncError) -> String {
        guard !server.isEmpty, inviteID.count == Wire.idSize, libraryID.count == Wire.idSize, epoch > 0,
              [r, key, secret, ownerInboxPublicKey].allSatisfy({ $0.count == Wire.keySize }),
              let encoded = server.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else {
            throw .invalidPayload
        }
        let fragment = [Wire.hex(libraryID), String(epoch)] + [r, key, secret, ownerInboxPublicKey].map(Wire.base64URL)
        return "yank://library/\(encoded)/\(Wire.hex(inviteID))#\(fragment.joined(separator: "."))"
    }

    public init(_ raw: String, server: String) throws(SyncError) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "yank", components.host?.lowercased() == "library",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, let fragment = components.percentEncodedFragment,
              let encoded = server.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else {
            throw .invalidPayload
        }
        let path = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        let fields = fragment.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard path.count == 3, path[0].isEmpty, path[1] == encoded,
              let inviteID = Wire.readHexID(String(path[2])), fields.count == 6,
              let libraryID = Wire.readHexID(fields[0]), let epoch = UInt64(fields[1]),
              epoch > 0, String(epoch) == fields[1],
              let r = Wire.readBase64URL(fields[2], count: Wire.keySize),
              let key = Wire.readBase64URL(fields[3], count: Wire.keySize),
              let secret = Wire.readBase64URL(fields[4], count: Wire.keySize),
              let owner = Wire.readBase64URL(fields[5], count: Wire.keySize) else { throw .invalidPayload }
        self.init(inviteID: inviteID, libraryID: libraryID, epoch: epoch, r: r, key: key, secret: secret,
                  ownerInboxPublicKey: owner)
    }
}
