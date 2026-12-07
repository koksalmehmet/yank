// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One row of the device list: a device the server signs in, joined with its entry in the encrypted
/// device list when the two can be matched.
public struct SyncListedDevice: Equatable, Identifiable, Sendable {
    /// The server's id. Pass it to `removeDevice`.
    public let id: String
    public let name: String
    public let kind: SyncDeviceKind
    /// From the encrypted device list; nil for a device that is not matched there.
    public let platform: SyncDevicePlatform?
    public let receivesClips: Bool
    public let lastUsedAt: Date?
    /// The last time the server heard from the device. A device not heard from for a day or more is not up to date.
    public let lastSeenAt: Date?
    public let isCurrent: Bool
    /// True for a device that cannot receive a new account key, because its app is too old to have a wrap key.
    /// Removing any device then makes this one pair again: "<name> (old version) will need to pair again."
    public let needsToPairAgainAfterRemoval: Bool

    init(_ device: SyncServerDevice, record: SyncDeviceRecord?) {
        id = device.id
        name = record?.name.value ?? device.name
        kind = device.kind
        platform = record?.platform.value
        receivesClips = record?.receivesClips?.value ?? false
        lastUsedAt = device.lastUsedAt > 0 ? Date(timeIntervalSince1970: TimeInterval(device.lastUsedAt)) : nil
        lastSeenAt = device.lastSeenAt > 0 ? Date(timeIntervalSince1970: TimeInterval(device.lastSeenAt)) : nil
        isCurrent = device.current
        needsToPairAgainAfterRemoval = !device.current && device.wrapKey == nil
    }
}

extension SyncAccountCoordinator {
    /// The device list for a server account: every device the server signs in. A device that left the server is
    /// not listed, whatever its entry in the encrypted list still says.
    /// A read, so it runs while another operation does and never answers busy.
    public func listedDevices() async throws(SyncAccountError) -> [SyncListedDevice] {
        let access = try await activeAccess()
        do {
            let list = try await access.client.listDevices(access.keys)
            let records = await access.devices.list()
            return try list.devices.map { SyncListedDevice($0, record: try record(for: $0, in: records)) }
        } catch { throw .wrap(error) }
    }

    /// Every device signed in to the account on the server, including browsers.
    /// A read, so it runs while another operation does and never answers busy.
    public func serverDevices() async throws(SyncAccountError) -> SyncServerDeviceList {
        let access = try await activeAccess()
        do { return try await access.client.listDevices(access.keys) }
        catch { throw .http(error) }
    }

    /// The devices in the encrypted device list that the server still approves. On an account that approves its
    /// devices, a removed device is not among them although its entry cannot be deleted. Senders use this list.
    public func approvedDevices() async throws(SyncAccountError) -> [SyncDeviceRecord] {
        let access = try await activeAccess()
        return try await approvedRecords(access)
    }

    func approvedRecords(_ access: SyncAccountAccess) async throws(SyncAccountError) -> [SyncDeviceRecord] {
        let records = await access.devices.list()
        guard try await serverRotatesKeys(access.client) else { return records }
        do {
            let list = try await access.client.listDevices(access.keys)
            guard list.gated else { return records }
            var approved: [SyncDeviceRecord] = []
            for candidate in records {
                if candidate.id == deviceID {
                    approved.append(candidate)
                    continue
                }
                for device in list.devices where !device.current {
                    if try record(for: device, in: [candidate]) != nil {
                        approved.append(candidate)
                        break
                    }
                }
            }
            return approved
        } catch { throw .wrap(error) }
    }

    /// The entry of the encrypted device list that belongs to a server device. A device is matched by the hash of
    /// its pairing request or by the reference it set itself, and the current device by its id.
    func record(for device: SyncServerDevice, in records: [SyncDeviceRecord]) throws(SyncError) -> SyncDeviceRecord? {
        if device.current { return records.first { $0.id == deviceID } }
        guard let hash = device.requestHash.flatMap({ Wire.readBase64URL($0, count: Wire.keySize) }) else { return nil }
        for record in records {
            if record.requestHash.value == hash { return record }
            if try sync.deviceRef(deviceID: record.id) == hash { return record }
        }
        return nil
    }
}
