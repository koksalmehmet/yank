// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncWakeOutcome: Sendable, Equatable {
    case sent, limited, failed(SyncHTTPError)
}

public struct SyncDeviceWake: Sendable, Equatable {
    public let deviceID: Data
    public let outcome: SyncWakeOutcome
}

extension SyncAccountCoordinator {
    public func pushKey(for accountID: Data) async throws(SyncAccountError) -> Data {
        let access = try await activeAccess()
        try await requireWritable(access)
        guard access.keys.accountID == accountID, journal.active == access.account else { throw .noActiveAccount }
        return access.keys.pushKey
    }

    public func clearPushRegistration() async throws(SyncAccountError) {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            let snapshot = await access.state.snapshot()
            let ownID = try SyncRecordID(collection: .devices, id: deviceID)
            guard snapshot.devices?[deviceID]?.hasPushRegistration == true ||
                    snapshot.acknowledgedDevice?.hasPushRegistration == true ||
                    snapshot.pending[ownID] != nil else { return }
            let engine = try SyncEngine(client: access.client, keys: access.keys, sync: sync, state: access.state,
                                        adapters: [access.devices])
            try await engine.pollDevices()
            guard let own = await access.devices.list().first(where: { $0.id == deviceID }) else { return }
            let profile = try SyncDeviceProfile(name: own.name.value, platform: own.platform.value,
                                               receivesClips: false)
            let cleared = try await access.devices.register(profile, requestHash: nil, now: clock())
            try await engine.publishDevice(cleared, adapter: access.devices)
            guard let published = await access.devices.list().first(where: { $0.id == deviceID }),
                  published.pushHandle.value == nil, published.receivesClips?.value == false else {
                throw SyncEngineError.conflictsExhausted
            }
        } catch {
            let failure = SyncAccountError.wrap(error)
            if let retirement = Self.retirementReported(by: failure) { throw .needsPairingAgain(retirement) }
            throw failure
        }
    }

    public func sendClip(_ text: String, clipID: Data, to target: Data) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            let devices = try await approvedRecords(access)
            guard let device = devices.first(where: { $0.id == target }), device.platform.value == .iOS,
                  device.receivesClips?.value == true,
                  let handle = device.pushHandle.value else { throw SyncAccountError.deviceHasNoPushHandle }
            let now = clock()
            let (expires, overflow) = now.addingReportingOverflow(Self.pushLifetime)
            guard !overflow else { throw SyncError.invalidExpiry }
            let payload = try sync.sealPushClip(text, clipID: clipID, expires: expires, now: now,
                                               accountID: access.keys.accountID, deviceID: device.id,
                                               pushKey: access.keys.pushKey)
            try await postPush(.clip(handle: handle, payload: payload), access: access)
        } catch { throw .wrap(error) }
    }

    /// Seals an alert for one phone and asks the relay to deliver it. The same alert is also written to the
    /// `notices` collection by the caller, which is how computers see it.
    public func sendNotice(type: SyncNoticeType, title: String, body: String, notice: Data?,
                           to target: Data) async throws(SyncAccountError) {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            let devices = try await approvedRecords(access)
            guard let device = devices.first(where: { $0.id == target }), device.platform.value == .iOS,
                  let handle = device.pushHandle.value else { throw SyncAccountError.deviceHasNoPushHandle }
            let now = clock()
            let (expires, overflow) = now.addingReportingOverflow(Self.pushLifetime)
            guard !overflow else { throw SyncError.invalidExpiry }
            let payload = try sync.sealPushNotice(type: type, title: title, body: body, notice: notice,
                                                  expires: expires, now: now, accountID: access.keys.accountID,
                                                  deviceID: device.id, pushKey: access.keys.pushKey)
            try await postPush(.notice(handle: handle, payload: payload), access: access)
        } catch { throw .wrap(error) }
    }

    /// Opens an alert the phone received. A payload that is not a notice, or was already shown, gives `nil`.
    public func receiveNotice(_ payload: Data) async throws(SyncAccountError) -> SyncPushNotice? {
        guard let active = journal.active, journal.joining == nil else { return nil }
        do {
            let state = try state(for: active.id)
            guard await state.retirement == nil else { return nil }
            let access = try await access(to: active)
            let now = clock()
            let message: SyncPushNotice
            do {
                message = try sync.openPushNotice(payload, now: now, accountID: active.id, deviceID: deviceID,
                                                  pushKey: access.keys.pushKey)
            } catch { return nil }
            guard journal.active == active, journal.joining == nil,
                  try await state.claimPushMessage(message.id, expires: message.expires, now: clock()) else {
                return nil
            }
            return message
        } catch { throw .wrap(error) }
    }

    public func receiveClip(_ payload: Data) async throws(SyncAccountError) -> SyncPushClip? {
        guard let active = journal.active, journal.joining == nil else { return nil }
        do {
            let state = try state(for: active.id)
            guard await state.retirement == nil else { return nil }
            let access = try await access(to: active)
            let now = clock()
            let message: SyncPushClip
            do {
                message = try sync.openPushClip(payload, now: now, accountID: active.id, deviceID: deviceID,
                                                pushKey: access.keys.pushKey)
            } catch { return nil }
            guard journal.active == active, journal.joining == nil,
                  try await state.claimPushMessage(message.id, expires: message.expires, now: clock()) else {
                return nil
            }
            return message
        } catch { throw .wrap(error) }
    }

    public func wakePhones() async throws(SyncAccountError) -> [SyncDeviceWake] {
        try begin()
        defer { end() }
        do {
            let access = try await activeAccess()
            try await requireWritable(access)
            var seen: Set<Data> = []
            var outcomes: [SyncDeviceWake] = []
            for device in try await approvedRecords(access) where device.id != deviceID && device.platform.value == .iOS {
                guard let handle = device.pushHandle.value, seen.insert(handle).inserted else { continue }
                try await requireWritable(access)
                guard !Task.isCancelled else { throw SyncAccountError.cancelled }
                let now = clock()
                let recent = (journal.wakeTimes ?? [:]).compactMapValues { entries -> [UInt64]? in
                    let remaining = entries.filter { $0 > now || now - $0 < Self.wakeWindow }
                    return remaining.isEmpty ? nil : remaining
                }
                guard recent[handle, default: []].count < Self.maxWakes else {
                    outcomes.append(.init(deviceID: device.id, outcome: .limited))
                    continue
                }
                try save {
                    $0.wakeTimes = recent
                    $0.wakeTimes?[handle, default: []].append(now)
                }
                let outcome: SyncWakeOutcome
                do {
                    try await postPush(.wake(handle: handle), access: access)
                    outcome = .sent
                } catch SyncAccountError.http(let error) {
                    outcome = .failed(error)
                } catch { throw error }
                outcomes.append(.init(deviceID: device.id, outcome: outcome))
            }
            return outcomes
        } catch { throw .wrap(error) }
    }

    private func postPush(_ request: SyncPushRequest, access: SyncAccountAccess) async throws(SyncAccountError) {
        #if DEBUG && os(macOS)
        if let directory = SyncPushOutbox.directory {
            do { try SyncPushOutbox.write(request, to: directory) }
            catch { throw .state(.inputOutput) }
            return
        }
        #endif
        do { try await access.client.push(access.keys, request) }
        catch {
            guard error == .accountUnknown else { throw .http(error) }
            do { try await access.state.markRetired(.unknown) }
            catch { throw .state(error) }
            throw .needsPairingAgain(.unknown)
        }
    }

    private static var pushLifetime: UInt64 { 24 * 60 * 60 }
    private static var wakeWindow: UInt64 { 60 * 60 }
    private static var maxWakes: Int { 3 }
}

#if DEBUG && os(macOS)
enum SyncPushOutbox {
    static var directory: URL? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-YankDebugPushOutbox"), arguments.indices.contains(index + 1),
              !arguments[index + 1].isEmpty else { return nil }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    static func write(_ request: SyncPushRequest, to directory: URL) throws {
        let payload: [String: Any]
        switch request {
        case .clip(_, let sealed):
            payload = [
                "aps": ["alert": ["title": "Yank", "body": "A clip was sent to this device."], "mutable-content": 1],
                "yank": Wire.base64URL(sealed)
            ]
        case .notice(_, let sealed):
            payload = [
                "aps": ["alert": ["title": "Yank", "body": "Yank has a notice for this device."], "mutable-content": 1],
                "yank": Wire.base64URL(sealed)
            ]
        case .wake:
            payload = ["aps": ["content-available": 1]]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("apns")
        try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys).write(to: file, options: .atomic)
    }
}
#endif
