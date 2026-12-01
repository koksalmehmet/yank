// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct SyncPushClip: Sendable, Equatable {
    public let id: Data
    public let clipID: Data
    public let text: String
    public let expires: UInt64
}

private struct PushJSON: Codable {
    let id: String
    let clip: String
    var text: String
    let expires: UInt64
}

public extension YankSync {
    static let pushPayloadLimit = 2048

    func sealPushClip(_ text: String, clipID: Data, expires: UInt64, now: UInt64,
                      accountID: Data, deviceID: Data, pushKey: Data) throws(SyncError) -> Data {
        try sealPushClip(text, clipID: clipID, expires: expires, now: now, accountID: accountID,
                         deviceID: deviceID, pushKey: pushKey, id: crypto.randomBytes(count: Wire.idSize),
                         salt: crypto.randomBytes(count: Wire.keySize))
    }

    func openPushClip(_ payload: Data, now: UInt64, accountID: Data, deviceID: Data,
                      pushKey: Data) throws(SyncError) -> SyncPushClip {
        guard payload.count <= Self.pushPayloadLimit else { throw .payloadTooLarge }
        try Wire.checkVersion(payload)
        guard payload.count >= Self.pushOverhead else { throw .invalidPayload }
        let salt = Data(payload.dropFirst().prefix(Wire.keySize))
        let material = try sealingMaterial(key: pushKey, salt: salt, info: pushInfo(deviceID: deviceID))
        let aad = try pushAAD(accountID: accountID, deviceID: deviceID, salt: salt)
        let bytes = try crypto.gcmOpen(key: material.key, nonce: material.nonce,
                                       ciphertext: Data(payload.dropFirst(1 + Wire.keySize)), aad: aad)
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
        let material = try sealingMaterial(key: pushKey, salt: salt, info: pushInfo(deviceID: deviceID))
        let aad = try pushAAD(accountID: accountID, deviceID: deviceID, salt: salt)
        return try Data([Wire.version]) + salt + crypto.gcmSeal(key: material.key, nonce: material.nonce,
                                                               plaintext: json, aad: aad)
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
