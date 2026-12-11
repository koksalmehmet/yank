// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SystemConfiguration

/// The name the person gave this Mac in System Settings, which is what other devices show.
enum ThisMac {
    static let fallbackName = "This Mac"

    static var name: String {
        guard let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?, !computerName.isEmpty else {
            return fallbackName
        }
        return computerName
    }
}
