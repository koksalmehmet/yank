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
    /// This is the device that asked.
    public let current: Bool
    /// True for a device that signed in with the recovery key on a gated account and waits for approval.
    /// It enters at `availableAt` (seconds since 1970) unless a device approves it earlier or denies it.
    public let pending: Bool?
    public let availableAt: Int64?
    /// SHA-256 of the pairing request that admitted the device, as base64url. The device's own entry in the
    /// encrypted device list holds the same hash.
    public let requestHash: String?
}

public struct SyncServerDeviceList: Decodable, Equatable, Sendable {
    /// Once true, the server signs in only devices that an existing device approved.
    public let gated: Bool
    public let devices: [SyncServerDevice]
}

public extension SyncServerClient {
    func listDevices(_ account: AccountKeys) async throws(SyncHTTPError) -> SyncServerDeviceList {
        try decodeValue(SyncServerDeviceList.self, await send("GET", "/v1/devices", account: account, expecting: [200]))
    }

    /// Admits a device key to the account. Do this before the device signs in.
    func approveDevice(_ account: AccountKeys, thumbprint: Data, name: String, kind: SyncDeviceKind,
                       requestHash: Data? = nil) async throws(SyncHTTPError) {
        guard thumbprint.count == Wire.keySize, validDeviceName(name),
              requestHash.map({ $0.count == Wire.keySize }) ?? true else { throw .invalidRequest }
        let body = try encodeValue(ApproveDevice(thumbprint: Wire.base64URL(thumbprint), name: name, kind: kind,
                                                 requestHash: requestHash.map(Wire.base64URL)))
        _ = try await send("POST", "/v1/devices/approve", account: account, body: body, expecting: [204])
    }

    /// Admits a pending device (see `SyncServerDevice.pending`) now instead of at its `availableAt`.
    /// `removeDevice` with the same id denies it.
    func approvePendingDevice(_ account: AccountKeys, id: String) async throws(SyncHTTPError) {
        _ = try await send("POST", "/v1/devices/" + id + "/approve", account: account, expecting: [204])
    }

    /// Turns on device approval. Every device that is signed in stays approved.
    func gateDevices(_ account: AccountKeys) async throws(SyncHTTPError) {
        _ = try await send("POST", "/v1/devices/gate", account: account, expecting: [204])
    }

    /// Ends one device on the server. Every other device keeps working. Throws `currentDevice`
    /// when `id` is the device that asks.
    func removeDevice(_ account: AccountKeys, id: String) async throws(SyncHTTPError) {
        _ = try await send("DELETE", "/v1/devices/" + id, account: account, expecting: [204])
    }
}

private struct ApproveDevice: Encodable {
    let thumbprint: String
    let name: String
    let kind: SyncDeviceKind
    let requestHash: String?
}
