// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(CryptoKit)
import CryptoKit
import Foundation

struct TypedTextLANAccount: Sendable {
    private let accountID: Data
    private let dataKey: Data
    private let sync: YankSync

    init(keys: AccountKeys, sync: YankSync) {
        accountID = keys.accountID
        dataKey = keys.dataKey
        self.sync = sync
    }

    var openingKeyID: Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("yank-typed-text-opening-key-v1".utf8) + accountID,
                                             using: SymmetricKey(data: dataKey)))
    }

    func key(for device: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: dataKey), salt: Data(),
                              info: Data("yank-lan-v1".utf8) + device, outputByteCount: Wire.keySize)
    }

    func seal(_ item: SyncLocalItem) throws(SyncError) -> SealedSyncRecord {
        let envelope = try SyncRecordEnvelope(item: item.json, files: [:]).encoded()
        return try sync.sealRecord(envelope, accountID: accountID, dataKey: dataKey,
                                   collection: .notices, recordID: item.id)
    }

    func open(_ record: SealedSyncRecord, id: Data) throws(SyncError) -> SyncIncomingItem {
        let opened = try sync.openRecord(record, accountID: accountID, dataKey: dataKey,
                                         collection: .notices, recordID: id)
        let envelope = try SyncRecordEnvelope(bytes: opened)
        return SyncIncomingItem(id: try SyncRecordID(collection: .notices, id: id), envelope: envelope)
    }
}

extension SyncAccountCoordinator {
    func typedTextLANAccount() async throws(SyncAccountError) -> TypedTextLANAccount {
        let access = try await activeAccess()
        try await requireWritable(access)
        return TypedTextLANAccount(keys: access.keys, sync: sync)
    }
}

enum TypedTextLANWire {
    static let maximumBody = 65_536
    static let ackBytes = 32
    static let tagWindow: TimeInterval = 600

    private struct Body: Codable {
        let v: UInt8
        let id: String
        let salt: String
        let ciphertext: String
    }

    static func window(at date: Date) -> UInt64 {
        UInt64(max(0, floor(date.timeIntervalSince1970 / tagWindow)))
    }

    static func tag(key: SymmetricKey, window: UInt64) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Wire.integer(window), using: key)
        return Wire.base64URL(Data(code.prefix(Wire.idSize)))
    }

    static func ack(key: SymmetricKey, id: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("ack".utf8) + id, using: key))
    }

    static func accepts(_ reply: Data, key: SymmetricKey, id: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(reply, authenticating: Data("ack".utf8) + id, using: key)
    }

    static func frame(id: Data, record: SealedSyncRecord) throws -> Data {
        let body = try JSONEncoder().encode(Body(v: Wire.version, id: Wire.hex(id),
                                                 salt: Wire.base64URL(record.writeSalt),
                                                 ciphertext: Wire.base64URL(record.ciphertext)))
        guard body.count <= maximumBody else { throw SyncError.invalidLength }
        return Wire.integer(UInt32(body.count)) + body
    }

    static func record(in bytes: Data) throws -> (id: Data, sealed: SealedSyncRecord) {
        guard String(data: bytes, encoding: .utf8) != nil else { throw SyncError.invalidFraming }
        let body = try JSONDecoder().decode(Body.self, from: bytes)
        guard body.v == Wire.version, let id = Wire.readHexID(body.id),
              let salt = Wire.readBase64URL(body.salt, count: Wire.keySize),
              let ciphertext = Wire.readBase64URL(body.ciphertext) else { throw SyncError.invalidRecord }
        return (id, SealedSyncRecord(writeSalt: salt, ciphertext: ciphertext))
    }
}
#endif
