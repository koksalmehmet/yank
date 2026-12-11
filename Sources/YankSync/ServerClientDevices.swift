// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncDeviceKind: String, Codable, Sendable {
    case app, browser
}

/// A device signed in to the account on the server: an app, or a browser that signed in with a passkey.
public struct SyncServerDevice: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: SyncDeviceKind
    public let createdAt: Int64
    public let lastUsedAt: Int64
    /// The device's last authenticated request, in seconds since 1970. The server writes it at most once an hour.
    public let lastSeenAt: Int64
    /// This is the device that asked.
    public let current: Bool
    /// SHA-256 of the pairing request that admitted the device, as base64url. The device's own entry in the
    /// encrypted device list holds the same hash.
    public let requestHash: String?
    /// The device's key thumbprint, its wrap key and the mac that vouches for them, as base64url. A device
    /// that has no wrap key cannot receive a new account key.
    let thumbprint: String?
    let wrapKey: String?
    let mac: String?
    /// True while the device has not collected the wrap of the newest account key.
    let wrapPending: Bool?

    /// A device the server has not heard from for this long is shown as unreachable.
    public static let unreachableAfter: TimeInterval = 24 * 60 * 60

    /// When the server last heard from the device. Nil for a device that has not made a request yet.
    public var lastSeen: Date? {
        lastSeenAt > 0 ? Date(timeIntervalSince1970: TimeInterval(lastSeenAt)) : nil
    }

    /// Whether the server has not heard from this device for `unreachableAfter`. The device that asked is never
    /// unreachable, and a device that has not made a request yet is.
    public func isUnreachable(now: Date = .now) -> Bool {
        guard !current else { return false }
        guard let lastSeen else { return true }
        return now.timeIntervalSince(lastSeen) > Self.unreachableAfter
    }
}

public struct SyncServerDeviceList: Decodable, Equatable, Sendable {
    /// Once true, the server signs in only devices that an existing device approved.
    public let gated: Bool
    /// How many times the account key has changed.
    public let epoch: Int
    /// True once the account has a recovery key that is separate from the account key.
    public let recovery: Bool
    /// When the recovery key was last set (account creation or a new recovery key, not a rotation), in seconds since
    /// 1970. Nil for an account without a separate recovery key.
    public let recoverySetAt: Int64?
    /// The recovery data that a rotation seals the new key chain to. Nil for an account without a recovery key.
    let recoveryData: SyncRecoveryData?
    public let devices: [SyncServerDevice]
}

/// The public part of the recovery data, with the mac that the account's data key makes over it.
struct SyncRecoveryData: Decodable, Equatable, Sendable {
    let handle: String
    let key: String
    let sealKey: String
    let mac: String
}

/// The recovery data of a recovery key, as the server stores it.
struct SyncRecoveryUpload: Encodable, Sendable {
    let handle: String
    let key: String
    let sealKey: String
    let mac: String
    let blob: String
    /// The account epoch of the chain the blob seals. Only a replacement and a rotation carry it.
    let epoch: Int?

    init(keys: RecoveryKeys, mac: Data, blob: Data, epoch: Int? = nil) {
        self.epoch = epoch
        handle = Wire.base64URL(keys.handle)
        key = Wire.base64URL(keys.authorityPublicKey)
        sealKey = Wire.base64URL(keys.sealPublicKey)
        self.mac = Wire.base64URL(mac)
        self.blob = Wire.base64URL(blob)
    }
}

/// The entry of the device that made a rotation's wraps. `macs` holds its mac under the data key of each epoch,
/// oldest first, so a device that missed rotations can check the mac for the epoch it knows.
struct SyncWrapSender: Codable, Sendable {
    let thumbprint: String
    let wrapKey: String
    let macs: [String]
    let name: String
    let kind: SyncDeviceKind
}

/// One entry of a rotation: a device that stays, with its new mac and, unless it is the device that rotates,
/// the whole new key chain wrapped to it.
struct SyncRotationWrap: Encodable, Sendable {
    let id: String
    let wrapKey: String
    let mac: String
    let wrapped: String
}

struct SyncRotation: Encodable, Sendable {
    let from: Int
    let to: Int
    let remove: String
    let authority: String
    /// The whole new recovery data: removing a device also gives the account a new recovery key.
    let recovery: SyncRecoveryUpload
    let sender: SyncWrapSender
    let wraps: [SyncRotationWrap]
    let drop: [String]
}

/// A wrap of the new key chain, addressed to this device.
struct SyncSelfWrap: Decodable, Sendable {
    let epoch: Int
    let sender: SyncWrapSender
    let wrapped: String
}

struct SyncRecoveryBlob: Decodable, Sendable {
    let account: String
    let epoch: Int
    let blob: String
}

public extension SyncServerClient {
    func listDevices(_ account: AccountKeys) async throws(SyncHTTPError) -> SyncServerDeviceList {
        try decodeValue(SyncServerDeviceList.self, await send("GET", "/v1/devices", account: account, expecting: [200]))
    }
}

extension SyncServerClient {
    /// Admits a device key to the account, with the wrap key and mac that let a later rotation reach it.
    /// Do this before the device signs in.
    func approveDevice(_ account: AccountKeys, thumbprint: Data, name: String, kind: SyncDeviceKind,
                       requestHash: Data? = nil, wrapKey: Data? = nil, mac: Data? = nil) async throws(SyncHTTPError) {
        guard thumbprint.count == Wire.keySize, validDeviceName(name),
              requestHash.map({ $0.count == Wire.keySize }) ?? true,
              (wrapKey == nil) == (mac == nil) else { throw .invalidRequest }
        let body = try encodeValue(ApproveDevice(thumbprint: Wire.base64URL(thumbprint), name: name, kind: kind,
                                                 requestHash: requestHash.map(Wire.base64URL),
                                                 wrapKey: wrapKey.map(Wire.base64URL), mac: mac.map(Wire.base64URL)))
        _ = try await send("POST", "/v1/devices/approve", account: account, body: body, expecting: [204])
    }

    /// Records this device's own wrap key and the mac an approving device made for it.
    /// `ref` names the device in the encrypted device list; the server keeps it only if the device has none.
    func setWrapKey(_ account: AccountKeys, wrapKey: Data, mac: Data, ref: Data) async throws(SyncHTTPError) {
        let body = try encodeValue(WrapKeyBody(wrapKey: Wire.base64URL(wrapKey), mac: Wire.base64URL(mac),
                                               ref: Wire.base64URL(ref)))
        _ = try await send("POST", "/v1/devices/wrap-key", account: account, body: body, expecting: [204])
    }

    /// The wrap of the newest account key addressed to this device, or nil when none waits.
    func fetchWrap(_ account: AccountKeys) async throws(SyncHTTPError) -> SyncSelfWrap? {
        do {
            return try decodeValue(SyncSelfWrap.self,
                                   await send("GET", "/v1/devices/self/wrap", account: account, expecting: [200]))
        } catch SyncHTTPError.notFound { return nil }
    }

    func acknowledgeWrap(_ account: AccountKeys) async throws(SyncHTTPError) {
        _ = try await send("DELETE", "/v1/devices/self/wrap", account: account, expecting: [204])
    }

    /// Changes the account to its next key epoch in one step (see `SyncRotation`).
    func rotate(_ account: AccountKeys, _ rotation: SyncRotation) async throws(SyncHTTPError) {
        _ = try await send("POST", "/v1/account/rotate", account: account, body: encodeValue(rotation),
                           expecting: [204])
    }

    /// Replaces the recovery data with data made with a new recovery key. The account key stays.
    func replaceRecovery(_ account: AccountKeys, _ recovery: SyncRecoveryUpload) async throws(SyncHTTPError) {
        _ = try await send("POST", "/v1/recovery/replace", account: account, body: encodeValue(recovery),
                           expecting: [204])
    }

    /// Stores the first recovery data of an account that has none.
    func setRecovery(_ account: AccountKeys, _ recovery: SyncRecoveryUpload) async throws(SyncHTTPError) {
        _ = try await send("POST", "/v1/recovery", account: account, body: encodeValue(recovery), expecting: [204])
    }

    /// The recovery blob filed under a recovery handle. Needs no sign-in. Throws `notFound` for an unknown handle.
    func fetchRecoveryBlob(handle: Data) async throws(SyncHTTPError) -> SyncRecoveryBlob {
        let body = try encodeValue(RecoveryHandleBody(handle: Wire.base64URL(handle)))
        return try decodeValue(SyncRecoveryBlob.self,
                               await send("POST", "/v1/recovery/fetch", body: body, expecting: [200]))
    }
}

private struct ApproveDevice: Encodable {
    let thumbprint: String
    let name: String
    let kind: SyncDeviceKind
    let requestHash: String?
    let wrapKey: String?
    let mac: String?
}

private struct WrapKeyBody: Encodable {
    let wrapKey: String
    let mac: String
    let ref: String
}

private struct RecoveryHandleBody: Encodable {
    let handle: String
}
