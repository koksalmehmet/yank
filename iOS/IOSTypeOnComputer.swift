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
    /// travels sealed through the `notices` collection and expires after five minutes. Returns whether it was
    /// queued.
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

    /// Sends text to the computer with this id and, when the app is not on screen, syncs at once so it does not
    /// wait for the next time the app opens. Returns the computer's name, or nil when it could not be sent.
    func sendInBackground(_ text: String, toComputerID id: String) async -> String? {
        guard let serverSync, let computer = serverSync.computers.first(where: { Wire.hex($0.id) == id }),
              send(text, to: computer) else { return nil }
        if !isForeground {
            do {
                guard try await serverSync.syncForPush() != nil else {
                    clipStoreLog.error("The sync was not available to send a typed-text notice from the background.")
                    return nil
                }
            } catch {
                clipStoreLog.error("Could not sync a typed-text notice from the background.")
                return nil
            }
        }
        return computer.name.value
    }

    private static func symbol(for platform: SyncDevicePlatform) -> String {
        platform == .macOS ? "laptopcomputer" : "desktopcomputer"
    }

    /// Tells the keyboard which computers it can offer to type on.
    func publishDictationDestinations() {
        let offered = (serverSync?.computers ?? []).map {
            DictationDestination(id: Wire.hex($0.id), name: $0.name.value, reachable: $0.pushHandle.value != nil,
                                 symbol: Self.symbol(for: $0.platform.value))
        }
        do {
            try KeyboardDictationBridge().setDestinations(offered)
        } catch {
            clipStoreLog.error("Could not tell the keyboard which computers it can type on.")
        }
    }
}
