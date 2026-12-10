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
    enum TypedTextDelivery: Equatable {
        case local, queued, failed
    }

    func send(_ text: String, to computer: SyncDeviceRecord) async -> TypedTextDelivery {
        guard !Task.isCancelled, settings.syncRoute == .yourServer, let serverSync,
              serverSync.computers.contains(where: { $0.id == computer.id }),
              let accountID = serverSync.accountIDHex, let own = serverSync.deviceID,
              !text.isEmpty, text.unicodeScalars.count <= Notice.maxTypedTextCharacters else { return .failed }
        let notice = Notice.typedText(text, from: Wire.hex(own), to: Wire.hex(computer.id), now: IOSSavedStore.now())
        var sealed: SealedSyncRecord?
        do {
            let sightings = try (isForeground ? typingLAN.sightings : KeyboardDictationBridge().lanSightings())
            if sightings.contains(where: \.isRecent) {
                let account = try await serverSync.typedTextLANAccount()
                guard !Task.isCancelled, settings.syncRoute == .yourServer, serverSync.accountIDHex == accountID,
                      serverSync.computers.contains(where: { $0.id == computer.id }) else { return .failed }
                let key = account.key(for: computer.id)
                let window = TypedTextLANWire.window(at: .now)
                let tags = Set([TypedTextLANWire.tag(key: key, window: window),
                                TypedTextLANWire.tag(key: key, window: window == 0 ? 0 : window - 1)])
                if let match = sightings.filter({ $0.isRecent && tags.contains($0.tag) }).max(by: { $0.seenAt < $1.seenAt }) {
                    let item = try NoticesCollectionAdapter.localItem(.live(notice))
                    let record = try account.seal(item)
                    sealed = record
                    let frame = try TypedTextLANWire.frame(id: item.id, record: record)
                    let delivery = IOSTypedTextLANDelivery(endpoint: match.endpoint, frame: frame, key: key, recordID: item.id)
                    if await delivery.send() { return .local }
                }
            }
        } catch {
            clipStoreLog.warning("Could not prepare local-network typing.")
        }
        guard !Task.isCancelled, settings.syncRoute == .yourServer, serverSync.accountIDHex == accountID,
              serverSync.computers.contains(where: { $0.id == computer.id }), !notice.isExpired(at: .now) else { return .failed }
        do {
            try notices.add(notice, sealed: sealed)
            return .queued
        } catch {
            clipStoreLog.error("Could not queue text for a computer.")
            return .failed
        }
    }

    /// Sends text to the computer with this id and, when the app is not on screen, syncs at once so it does not
    /// wait for the next time the app opens. Returns the computer's name, or nil when it could not be sent.
    func sendInBackground(_ text: String, toComputerID id: String) async -> String? {
        guard let serverSync, let computer = serverSync.computers.first(where: { Wire.hex($0.id) == id }) else {
            return nil
        }
        let delivery = await send(text, to: computer)
        guard delivery != .failed else { return nil }
        if delivery == .queued, !isForeground {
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

    func updateTypingDiscovery(visible: Bool) {
        if visible, isForeground, settings.syncRoute == .yourServer, !(serverSync?.computers.isEmpty ?? true) {
            typingLAN.start()
        } else {
            typingLAN.stop()
        }
    }

    /// Tells the keyboard which computers it can offer to type on.
    func publishDictationDestinations() {
        let offered = (serverSync?.computers ?? []).map {
            DictationDestination(id: Wire.hex($0.id), name: $0.name.value, reachable: true,
                                 symbol: Self.symbol(for: $0.platform.value))
        }
        do {
            try KeyboardDictationBridge().setDestinations(offered)
        } catch {
            clipStoreLog.error("Could not tell the keyboard which computers it can type on.")
        }
    }
}
