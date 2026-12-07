// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension ServerSyncController {
    /// The paired computers a phone can send text to.
    var computers: [SyncDeviceRecord] {
        guard case .active = accountStatus else { return [] }
        return devices.filter { device in
            switch device.platform.value {
            case .macOS, .windows, .linux: device.id != deviceID
            default: false
            }
        }
    }
}

extension IOSAppRuntime {
    /// Sends text to a computer, which types it where its cursor is when its own setting allows. The text
    /// travels sealed through the `notices` collection and expires after five minutes.
    func send(_ text: String, to computer: SyncDeviceRecord) -> Bool {
        guard let own = serverSync?.deviceID, !text.isEmpty, text.count <= Notice.maxTypedTextCharacters else {
            return false
        }
        do {
            try notices.add(.typedText(text, from: Wire.hex(own), to: Wire.hex(computer.id), now: IOSSavedStore.now()))
            return true
        } catch {
            clipStoreLog.error("Could not queue text for a computer.")
            return false
        }
    }
}
