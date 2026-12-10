// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Network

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
    private static let typingDiscoveryTimeout: Duration = .milliseconds(400)
    private static let typingDiscoveryPoll: Duration = .milliseconds(40)

    enum TypedTextDelivery: Equatable {
        case local, queued, failed
    }

    func send(_ text: String, to computer: SyncDeviceRecord, discover: Bool = false) async -> TypedTextDelivery {
        guard !Task.isCancelled, settings.syncRoute == .yourServer, let serverSync,
              serverSync.computers.contains(where: { $0.id == computer.id }),
              let accountID = serverSync.accountIDHex, let own = serverSync.deviceID,
              !text.isEmpty, text.unicodeScalars.count <= Notice.maxTypedTextCharacters else { return .failed }
        let notice = Notice.typedText(text, from: Wire.hex(own), to: Wire.hex(computer.id), now: IOSSavedStore.now())
        let discovery = discover && isForeground ? IOSTypedTextLANBrowser() : nil
        discovery?.start()
        defer { discovery?.stop() }
        var sealed: SealedSyncRecord?
        do {
            let sightings = try (isForeground ? typingLAN.sightings : KeyboardDictationBridge().lanSightings())
            if discovery != nil || sightings.contains(where: \.isRecent) {
                let account = try await serverSync.typedTextLANAccount()
                guard !Task.isCancelled, settings.syncRoute == .yourServer, serverSync.accountIDHex == accountID,
                      serverSync.computers.contains(where: { $0.id == computer.id }) else { return .failed }
                let key = account.key(for: computer.id)
                let window = TypedTextLANWire.window(at: .now)
                let tags = Set([TypedTextLANWire.tag(key: key, window: window),
                                TypedTextLANWire.tag(key: key, window: window == 0 ? 0 : window - 1)])
                let endpoint: NWEndpoint?
                if let known = typingEndpoint(in: sightings, tags: tags, using: typingLAN) {
                    endpoint = known
                } else if let discovery {
                    endpoint = try await discoverTypingEndpoint(tags: tags, using: discovery)
                } else {
                    endpoint = nil
                }
                if let endpoint, !Task.isCancelled, settings.syncRoute == .yourServer,
                   serverSync.accountIDHex == accountID, serverSync.computers.contains(where: { $0.id == computer.id }) {
                    let item = try NoticesCollectionAdapter.localItem(.live(notice))
                    let record = try account.seal(item)
                    sealed = record
                    let frame = try TypedTextLANWire.frame(id: item.id, record: record)
                    let delivery = IOSTypedTextLANDelivery(endpoint: endpoint, frame: frame, key: key, recordID: item.id)
                    if await delivery.send() { return .local }
                }
            }
        } catch is CancellationError {
            return .failed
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

    private func typingEndpoint(in sightings: [TypedTextLANSighting], tags: Set<String>,
                                using browser: IOSTypedTextLANBrowser) -> NWEndpoint? {
        sightings.filter { $0.isRecent && tags.contains($0.tag) }
            .sorted { $0.seenAt > $1.seenAt }.lazy.compactMap { browser.endpoint(for: $0) }.first
    }

    private func discoverTypingEndpoint(tags: Set<String>, using browser: IOSTypedTextLANBrowser) async throws -> NWEndpoint? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.typingDiscoveryTimeout)
        while isForeground {
            if let endpoint = typingEndpoint(in: browser.sightings, tags: tags, using: browser) { return endpoint }
            guard clock.now < deadline else { break }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: Self.typingDiscoveryPoll)))
        }
        return nil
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
    func publishDictationDestinations() async {
        let accountID = serverSync?.accountIDHex
        let account: TypedTextLANAccount?
        if settings.syncRoute == .yourServer, let serverSync, !serverSync.computers.isEmpty {
            do { account = try await serverSync.typedTextLANAccount() }
            catch {
                account = nil
                clipStoreLog.warning("Could not prepare nearby typing destinations for the keyboard.")
            }
        } else {
            account = nil
        }
        guard !Task.isCancelled, serverSync?.accountIDHex == accountID else { return }
        let computers = settings.syncRoute == .yourServer ? serverSync?.computers ?? [] : []
        let window = TypedTextLANWire.window(at: .now)
        let offered = computers.map { computer in
            let tags = account.map { account in
                let key = account.key(for: computer.id)
                let firstWindow = window == 0 ? 0 : window - 1
                return (firstWindow...(window + 1)).map { slot in
                    DictationDestination.LANTag(value: TypedTextLANWire.tag(key: key, window: slot),
                                               validFrom: Date(timeIntervalSince1970: Double(slot) * TypedTextLANWire.tagWindow),
                                               validUntil: Date(timeIntervalSince1970: Double(slot + 2) * TypedTextLANWire.tagWindow))
                }
            }
            return DictationDestination(id: Wire.hex(computer.id), name: computer.name.value,
                                        symbol: Self.symbol(for: computer.platform.value), lanTags: tags)
        }
        do {
            try KeyboardDictationBridge().setDestinations(offered)
        } catch {
            clipStoreLog.error("Could not tell the keyboard which computers it can type on.")
        }
    }
}
