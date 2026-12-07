// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One row of the device list: a device the server signs in, joined with its entry in the encrypted
/// device list when the two can be matched.
public struct SyncListedDevice: Equatable, Identifiable, Sendable {
    /// The server's id. Pass it to `removeDevice`, `approvePendingDevice` or `SyncServerClient.approvePendingDevice`.
    public let id: String
    public let name: String
    public let kind: SyncDeviceKind
    /// From the encrypted device list; nil for a device that is not matched there.
    public let platform: SyncDevicePlatform?
    public let receivesClips: Bool
    public let lastUsedAt: Date?
    public let isCurrent: Bool
    /// When set, the device waits for approval and enters at this time unless a device denies it.
    public let pendingUntil: Date?

    init(_ device: SyncServerDevice, records: [SyncDeviceRecord], ownID: Data) {
        let hash = device.requestHash.flatMap { Wire.readBase64URL($0, count: Wire.keySize) }
        let record = records.first { device.current ? $0.id == ownID : hash != nil && $0.requestHash.value == hash }
        id = device.id
        name = record?.name.value ?? device.name
        kind = device.kind
        platform = record?.platform.value
        receivesClips = record?.receivesClips?.value ?? false
        lastUsedAt = device.lastUsedAt > 0 ? Date(timeIntervalSince1970: TimeInterval(device.lastUsedAt)) : nil
        isCurrent = device.current
        pendingUntil = device.pending == true ? device.availableAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } : nil
    }
}

extension SyncAccountCoordinator {
    /// The device list for a server account: every device the server signs in, with pending devices last.
    /// A device that left the server is not listed, whatever its entry in the encrypted list still says.
    public func listedDevices() async throws(SyncAccountError) -> [SyncListedDevice] {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        let list: SyncServerDeviceList
        do { list = try await access.client.listDevices(access.keys) }
        catch { throw .http(error) }
        let records = await access.state.deviceRecords()
        return list.devices.map { SyncListedDevice($0, records: records, ownID: deviceID) }
    }

    /// Admits a pending device now. Use `removeDevice` with its id to deny it.
    public func approvePendingDevice(id: String) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        do { try await access.client.approvePendingDevice(access.keys, id: id) }
        catch { throw .http(error) }
    }

    /// Every device signed in to the account on the server, including browsers.
    public func serverDevices() async throws(SyncAccountError) -> SyncServerDeviceList {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        do { return try await access.client.listDevices(access.keys) }
        catch { throw .http(error) }
    }

    /// Ends one device without touching the others. With `alsoChangeKey` the account key changes
    /// afterwards, which also locks out a lost or stolen device that kept the recovery key. The
    /// other devices then pair again, so offer it only for a lost or stolen device.
    public func removeDevice(id: String, alsoChangeKey: Bool = false,
                             onProgress: @escaping @Sendable (SyncKeyChangeUpdate) async -> Void = { _ in })
        async throws(SyncAccountError) -> SyncKeyChangeProgress? {
        let accountID = try await endServerDevice(id)
        guard alsoChangeKey else { return nil }
        return try await changeAccountKey(for: accountID, onProgress: onProgress)
    }

    private func endServerDevice(_ id: String) async throws(SyncAccountError) -> Data {
        try begin()
        defer { end() }
        let access = try await activeAccess()
        try await requireWritable(access)
        do { try await access.client.removeDevice(access.keys, id: id) }
        catch { throw .http(error) }
        return access.keys.accountID
    }
}
