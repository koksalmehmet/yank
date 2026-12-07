// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncAccountCoordinator {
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
