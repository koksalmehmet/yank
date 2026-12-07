// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// How an Apple device describes itself to the other devices on the same Apple Account.
public struct SyncAppleDeviceDescription: Equatable, Sendable {
    public let name: String
    /// "macOS" or "iOS".
    public let platform: String

    public init(name: String, platform: String) {
        self.name = name
        self.platform = platform
    }
}

/// A device that syncs through the person's Apple Account (iCloud), as it describes itself in the account's device
/// zone. It is listed next to the devices the server signs in, and it cannot be removed from Yank.
public struct SyncAppleDevice: Equatable, Identifiable, Sendable {
    /// The install's device identifier, the name of its record.
    public let id: String
    public let name: String
    /// "macOS" or "iOS".
    public let platform: String
    public let lastSeenAt: Date
    public let isCurrent: Bool

    /// What the row says in place of a remove action.
    public static let note = "Signed in with your Apple Account"

    public init(id: String, name: String, platform: String, lastSeenAt: Date, isCurrent: Bool) {
        self.id = id
        self.name = name
        self.platform = platform
        self.lastSeenAt = lastSeenAt
        self.isCurrent = isCurrent
    }
}
