// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncPushClip: Sendable, Equatable {
    public let id: Data
    public let clipID: Data
    public let text: String
    public let expires: UInt64
}

/// What an alert is about. The wire names are the ones in `docs/SYNC-PROTOCOL.md`, Appendix C.
public enum SyncNoticeType: String, Codable, Sendable {
    case keepAwake = "keep-awake"
    case meeting
}

public struct SyncPushNotice: Sendable, Equatable {
    public let id: Data
    public let type: SyncNoticeType
    public let title: String
    public let body: String
    /// The id of the matching record in the `notices` collection, when there is one.
    public let notice: Data?
    public let expires: UInt64
}

private struct PushJSON: Codable {
    let id: String
    let clip: String
    var text: String
    let expires: UInt64
}

private struct NoticeJSON: Codable {
    static let kind = "notice"

    let id: String
    let kind: String
    let type: SyncNoticeType
    let title: String
    var body: String
    let notice: String?
    let expires: UInt64
}

public extension YankSync {
    static let pushPayloadLimit = 2048
    static let noticeTitleLimit = 64
    static let noticeBodyLimit = 240

    func sealPushClip(_ text: String, clipID: Data, expires: UInt64, now: UInt64,
                      accountID: Data, deviceID: Data, pushKey: Data) throws(SyncError) -> Data {
        try sealPushClip(text, clipID: clipID, expires: expires, now: now, accountID: accountID,
                         deviceID: deviceID, pushKey: pushKey, id: crypto.randomBytes(count: Wire.idSize),
                         salt: crypto.randomBytes(count: Wire.keySize))
    }

    func openPushClip(_ payload: Data, now: UInt64, accountID: Data, deviceID: Data,
                      pushKey: Data) throws(SyncError) -> SyncPushClip {
        let bytes = try openPushBytes(payload, accountID: accountID, deviceID: deviceID, pushKey: pushKey)
        let json: PushJSON
        do {
            json = try JSONDecoder().decode(PushJSON.self, from: bytes)
        } catch {
            throw .invalidPayload
        }
        guard let id = Wire.readBase64URL(json.id, count: Wire.idSize),
              let clipID = Wire.readBase64URL(json.clip, count: Wire.idSize) else { throw .invalidPayload }
        try checkPushExpiry(json.expires, now: now)
        return SyncPushClip(id: id, clipID: clipID, text: json.text, expires: json.expires)
    }

    /// Seals an alert for a phone. The title and body are cut to their limits, and the body is cut further,
    /// between characters, until the payload fits.
    func sealPushNotice(type: SyncNoticeType, title: String, body: String, notice: Data?, expires: UInt64,
                        now: UInt64, accountID: Data, deviceID: Data, pushKey: Data) throws(SyncError) -> Data {
        try sealPushNotice(type: type, title: title, body: body, notice: notice, expires: expires, now: now,
                           accountID: accountID, deviceID: deviceID, pushKey: pushKey,
                           id: crypto.randomBytes(count: Wire.idSize), salt: crypto.randomBytes(count: Wire.keySize))
    }

    func openPushNotice(_ payload: Data, now: UInt64, accountID: Data, deviceID: Data,
                        pushKey: Data) throws(SyncError) -> SyncPushNotice {
        let bytes = try openPushBytes(payload, accountID: accountID, deviceID: deviceID, pushKey: pushKey)
        let json: NoticeJSON
        do {
            json = try JSONDecoder().decode(NoticeJSON.self, from: bytes)
        } catch {
            throw .invalidPayload
        }
        guard json.kind == NoticeJSON.kind, json.title.count <= Self.noticeTitleLimit,
              json.body.count <= Self.noticeBodyLimit,
              let id = Wire.readBase64URL(json.id, count: Wire.idSize) else { throw .invalidPayload }
        var notice: Data?
        if let encoded = json.notice {
            guard let record = Wire.readBase64URL(encoded, count: Wire.idSize) else { throw .invalidPayload }
            notice = record
        }
        try checkPushExpiry(json.expires, now: now)
        return SyncPushNotice(id: id, type: json.type, title: json.title, body: json.body, notice: notice,
                              expires: json.expires)
    }
}

extension YankSync {
    private static let pushOverhead = 1 + Wire.keySize + Wire.tagSize
    private static let pushLifetime: UInt64 = 24 * 60 * 60

    @_spi(SelfTest) public func pushInfo(deviceID: Data) throws(SyncError) -> Data {
        guard deviceID.count == Wire.idSize else { throw .invalidLength }
        return try Wire.labeled("push", deviceID)
    }

    @_spi(SelfTest) public func pushAAD(accountID: Data, deviceID: Data, salt: Data) throws(SyncError) -> Data {
        guard accountID.count == Wire.idSize, deviceID.count == Wire.idSize, salt.count == Wire.keySize
        else { throw .invalidLength }
        return try Wire.labeled("push-aad", accountID, deviceID, salt)
    }

    @_spi(SelfTest) public func sealPushClip(_ text: String, clipID: Data, expires: UInt64, now: UInt64, accountID: Data,
                      deviceID: Data, pushKey: Data, id: Data, salt: Data) throws(SyncError) -> Data {
        try checkPushExpiry(expires, now: now)
        let json = try pushJSON(text, clipID: clipID, expires: expires, id: id)
        return try sealPushBytes(json, accountID: accountID, deviceID: deviceID, pushKey: pushKey, salt: salt)
    }

    func sealPushNotice(type: SyncNoticeType, title: String, body: String, notice: Data?, expires: UInt64,
                        now: UInt64, accountID: Data, deviceID: Data, pushKey: Data, id: Data,
                        salt: Data) throws(SyncError) -> Data {
        try checkPushExpiry(expires, now: now)
        guard id.count == Wire.idSize, notice == nil || notice?.count == Wire.idSize else { throw .invalidLength }
        var json = NoticeJSON(id: Wire.base64URL(id), kind: NoticeJSON.kind, type: type,
                              title: String(title.prefix(Self.noticeTitleLimit)),
                              body: String(body.prefix(Self.noticeBodyLimit)),
                              notice: notice.map(Wire.base64URL), expires: expires)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let budget = Self.pushPayloadLimit - Self.pushOverhead
        var encoded: Data
        do {
            encoded = try encoder.encode(json)
            while encoded.count > budget, !json.body.isEmpty {
                json.body.removeLast()
                encoded = try encoder.encode(json)
            }
        } catch {
            throw .invalidPayload
        }
        guard encoded.count <= budget else { throw .payloadTooLarge }
        return try sealPushBytes(encoded, accountID: accountID, deviceID: deviceID, pushKey: pushKey, salt: salt)
    }

    private func sealPushBytes(_ json: Data, accountID: Data, deviceID: Data, pushKey: Data,
                               salt: Data) throws(SyncError) -> Data {
        let material = try sealingMaterial(key: pushKey, salt: salt, info: pushInfo(deviceID: deviceID))
        let aad = try pushAAD(accountID: accountID, deviceID: deviceID, salt: salt)
        return try Data([Wire.version]) + salt + crypto.gcmSeal(key: material.key, nonce: material.nonce,
                                                               plaintext: json, aad: aad)
    }

    fileprivate func openPushBytes(_ payload: Data, accountID: Data, deviceID: Data,
                                   pushKey: Data) throws(SyncError) -> Data {
        guard payload.count <= Self.pushPayloadLimit else { throw .payloadTooLarge }
        try Wire.checkVersion(payload)
        guard payload.count >= Self.pushOverhead else { throw .invalidPayload }
        let salt = Data(payload.dropFirst().prefix(Wire.keySize))
        let material = try sealingMaterial(key: pushKey, salt: salt, info: pushInfo(deviceID: deviceID))
        let aad = try pushAAD(accountID: accountID, deviceID: deviceID, salt: salt)
        return try crypto.gcmOpen(key: material.key, nonce: material.nonce,
                                  ciphertext: Data(payload.dropFirst(1 + Wire.keySize)), aad: aad)
    }

    @_spi(SelfTest) public func pushJSON(_ text: String, clipID: Data, expires: UInt64, id: Data) throws(SyncError) -> Data {
        guard id.count == Wire.idSize, clipID.count == Wire.idSize else { throw .invalidLength }
        var json = PushJSON(id: Wire.base64URL(id), clip: Wire.base64URL(clipID), text: "", expires: expires)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let budget = Self.pushPayloadLimit - Self.pushOverhead
        do {
            var best = try encoder.encode(json)
            let textBudget = budget - best.count
            var boundaries = [text.startIndex]
            var remaining = textBudget
            var index = text.startIndex
            while index < text.endIndex {
                let next = text.index(after: index)
                remaining -= text.utf8.distance(from: index, to: next)
                if remaining < 0 { break }
                boundaries.append(next)
                index = next
            }

            var low = 1
            var high = boundaries.count - 1
            while low <= high {
                let middle = low + (high - low) / 2
                json.text = String(text[..<boundaries[middle]])
                let encoded = try encoder.encode(json)
                if encoded.count <= budget {
                    best = encoded
                    low = middle + 1
                } else {
                    high = middle - 1
                }
            }
            return best
        } catch {
            throw .invalidPayload
        }
    }

    private func checkPushExpiry(_ expires: UInt64, now: UInt64) throws(SyncError) {
        guard expires > now else { throw .expired }
        guard expires - now <= Self.pushLifetime else { throw .invalidExpiry }
    }
}
