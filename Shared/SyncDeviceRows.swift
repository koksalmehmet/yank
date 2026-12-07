// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One row of the Devices list: a device the server signs in, or an Apple device that syncs through the person's
/// Apple Account. An Apple row cannot be removed and says `SyncAppleDevice.note` in place of a remove action.
enum SyncDeviceRow: Identifiable, Equatable {
    case server(SyncServerDevice)
    case apple(SyncAppleDevice)

    var id: String {
        switch self {
        case .server(let device): "server-\(device.id)"
        case .apple(let device): "apple-\(device.id)"
        }
    }

    var name: String {
        switch self {
        case .server(let device): device.name
        case .apple(let device): device.name
        }
    }

    /// Only a server device that is not this one can be removed.
    var isRemovable: Bool {
        switch self {
        case .server(let device): !device.current
        case .apple: false
        }
    }

    /// The server's devices, then the Apple devices that are not already among them. An Apple device that is also
    /// signed in to the server shows once, as its server row; the two are matched by name, since they share no id.
    static func merged(server: [SyncServerDevice], apple: [SyncAppleDevice]) -> [SyncDeviceRow] {
        let serverNames = Set(server.map { $0.name.lowercased() })
        let appleOnly = apple.filter { !serverNames.contains($0.name.lowercased()) }
        return server.map(SyncDeviceRow.server) + appleOnly.map(SyncDeviceRow.apple)
    }
}
