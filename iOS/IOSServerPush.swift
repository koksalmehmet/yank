// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Observation
import OSLog
import UIKit
import UserNotifications

@MainActor
@Observable
final class IOSServerPush {
    private struct Registration: Codable {
        let accountID: Data?
        let address: String
        let token: String
        let environment: String
        let handle: Data
        let expires: Date
    }

    private struct RelayResponse: Decodable {
        let handle: String
        let expires: Date
    }

    private static let registrationService = "YankPush.Registration"
    private static let registrationAccount = "current"
    private static let revocationsAccount = "pendingRevocations"
    private static let preference = "YankReceiveClips"
    private static let renewalLead: TimeInterval = 24 * 60 * 60
    private static let minimumRefreshInterval: TimeInterval = 60
    private static let requestTimeout: TimeInterval = 15
    private let relay: SyncServerAddress?
    #if DEBUG && targetEnvironment(simulator)
    private let usesDebugRelay: Bool
    #endif
    private let transport = URLSessionSyncTransport()
    private let log: Logger
    private var accountID: Data?
    private var coordinator: SyncAccountCoordinator?
    private var token: Data?
    private var registrationDidFail = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var revocationTask: Task<Void, Never>?
    enum SentClipDelivery: Equatable {
        case ready
        case notificationsOff
        case waitingForRegistration
        case registrationFailed
        case storageUnavailable
    }

    private(set) var receivesClips = false
    private(set) var updatingPreference = false
    private(set) var storageUnavailable = false
    private(set) var delivery: SentClipDelivery = .ready

    init() {
        let log = Logger(subsystem: "com.thepatientzero.yank", category: "Push")
        self.log = log
        var address = Bundle.main.object(forInfoDictionaryKey: "YankPushRelayURL") as? String
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let override = arguments.firstIndex(of: "-YankDebugPushRelay")
        if let override { address = arguments.indices.contains(override + 1) ? arguments[override + 1] : nil }
        #if targetEnvironment(simulator)
        usesDebugRelay = override != nil
        #endif
        #endif
        if let address, !address.isEmpty {
            do { relay = try SyncServerAddress(address) }
            catch {
                log.error("The configured push relay URL is invalid.")
                relay = nil
            }
        } else {
            relay = nil
        }
    }

    var isAvailable: Bool { relay != nil }
    var canReceiveClips: Bool { isAvailable && accountID != nil }

    func activate(_ coordinator: SyncAccountCoordinator, accountID: Data,
                  onDeviceChange: @escaping @MainActor () -> Void) {
        if self.accountID != accountID {
            receivesClips = false
            clearIdentityForOtherAccount(accountID)
        }
        self.accountID = accountID
        self.coordinator = coordinator
        self.onDeviceChange = onDeviceChange
        requestDeviceToken()
        scheduleRefresh()
    }

    private func requestDeviceToken() {
        #if DEBUG && targetEnvironment(simulator)
        if usesDebugRelay {
            if let coordinator {
                let id = coordinator.deviceID
                token = id + id
            }
            return
        }
        #endif
        registrationDidFail = false
        UIApplication.shared.registerForRemoteNotifications()
    }

    func clearUnconfiguredDevice(_ coordinator: SyncAccountCoordinator) async throws(SyncAccountError) {
        deactivate()
        let devices = try await coordinator.listDevices()
        guard let own = devices.first(where: { $0.id == coordinator.deviceID }),
              own.pushHandle.value != nil || own.receivesClips?.value == true else { return }
        do {
            try await coordinator.updateDevice(SyncDeviceProfile(name: own.name.value, platform: .iOS,
                                                                 receivesClips: false))
        } catch { throw .wrap(error) }
    }

    func reportRegistrationClearFailure() {
        log.notice("Could not remove the iPhone’s push handle from the sync server.")
    }

    @ObservationIgnored private var onDeviceChange: (@MainActor () -> Void)?

    func receivedDeviceToken(_ token: Data) {
        #if DEBUG && targetEnvironment(simulator)
        guard !usesDebugRelay else { return }
        #endif
        let changed = self.token != token
        let clearedFailure = registrationDidFail
        registrationDidFail = false
        guard changed || clearedFailure else { return }
        self.token = token
        scheduleRefresh()
    }

    func registrationFailed(_ error: any Error) {
        #if DEBUG && targetEnvironment(simulator)
        guard !usesDebugRelay else { return }
        #endif
        log.error("Notification registration failed: \(error.localizedDescription, privacy: .public)")
        guard token == nil else { return }
        registrationDidFail = true
        if receivesClips && !storageUnavailable && delivery != .notificationsOff {
            delivery = .registrationFailed
        }
        scheduleRefresh()
    }

    func pause() {
        coordinator = nil
        onDeviceChange = nil
        refreshTask?.cancel()
    }

    func drain() async {
        pause()
        await refreshTask?.value
        refreshTask = nil
    }

    func deactivate() {
        do { try deactivateForLeave() }
        catch { log.error("Could not clear the phone’s push credentials.") }
    }

    func deactivateForLeave() throws {
        pause()
        accountID = nil
        receivesClips = false
        registrationDidFail = false
        delivery = .ready
        UserDefaults.standard.removeObject(forKey: Self.preference)
        do {
            try clearNotificationStorage()
            let keychain = PushKeychain()
            if let registration = try keychain.load(Registration.self, service: Self.registrationService,
                                                    account: Self.registrationAccount) {
                try retireRegistration(registration, keychain: keychain)
            }
            storageUnavailable = false
        } catch {
            storageUnavailable = true
            throw error
        }
    }

    func retryPendingRevocations() {
        guard revocationTask == nil else { return }
        revocationTask = Task { [weak self] in
            defer { self?.revocationTask = nil }
            while let self, !Task.isCancelled {
                let keychain = PushKeychain()
                do {
                    let pending = try self.pendingRevocations(keychain)
                    guard !pending.isEmpty else { return }
                    let current = try keychain.load(Registration.self, service: Self.registrationService,
                                                    account: Self.registrationAccount)
                    var remaining = false
                    for registration in pending {
                        if registration.expires > .now, let current, self.sameRelayHandle(registration, current) {
                            remaining = true
                            continue
                        }
                        do {
                            try await self.revoke(registration)
                            try self.removePendingRevocation(registration, keychain: keychain)
                        } catch {
                            remaining = true
                            self.log.notice("The relay could not revoke the phone’s push registration.")
                        }
                    }
                    if !remaining { continue }
                } catch {
                    self.log.error("Could not read pending push registration removals.")
                }
                do { try await Task.sleep(for: .seconds(Self.minimumRefreshInterval)) }
                catch { return }
            }
        }
    }

    private func pendingRevocations(_ keychain: PushKeychain) throws -> [Registration] {
        try keychain.load([Registration].self, service: Self.registrationService,
                          account: Self.revocationsAccount) ?? []
    }

    private func sameRelayHandle(_ first: Registration, _ second: Registration) -> Bool {
        first.address == second.address && first.handle == second.handle
    }

    private func queueRevocation(_ registration: Registration, keychain: PushKeychain) throws {
        guard registration.expires > .now else { return }
        var pending = try pendingRevocations(keychain)
        if !pending.contains(where: { sameRelayHandle($0, registration) }) {
            pending.append(Registration(accountID: nil, address: registration.address, token: registration.token,
                                        environment: registration.environment, handle: registration.handle,
                                        expires: registration.expires))
            try keychain.store(pending, service: Self.registrationService, account: Self.revocationsAccount)
        }
    }

    private func removePendingRevocation(_ registration: Registration, keychain: PushKeychain) throws {
        let pending = try pendingRevocations(keychain).filter { !sameRelayHandle($0, registration) }
        if pending.isEmpty {
            try keychain.delete(service: Self.registrationService, account: Self.revocationsAccount)
        } else {
            try keychain.store(pending, service: Self.registrationService, account: Self.revocationsAccount)
        }
    }

    private func retireRegistration(_ registration: Registration, keychain: PushKeychain) throws {
        try queueRevocation(registration, keychain: keychain)
        try keychain.delete(service: Self.registrationService, account: Self.registrationAccount)
        retryPendingRevocations()
    }

    func setReceivesClips(_ enabled: Bool) async {
        guard isAvailable, let accountID, !updatingPreference else { return }
        updatingPreference = true
        defer { updatingPreference = false }
        do {
            if enabled {
                let center = UNUserNotificationCenter.current()
                let settings = await center.notificationSettings()
                if settings.authorizationStatus == .notDetermined {
                    guard try await center.requestAuthorization(options: [.alert]) else {
                        delivery = .notificationsOff
                        return
                    }
                } else {
                    guard Self.allowsAlerts(settings) else {
                        delivery = .notificationsOff
                        return
                    }
                }
                guard self.accountID == accountID, !Task.isCancelled else { return }
                _ = try PushKeychain.shared()
                UserDefaults.standard.set(accountID, forKey: Self.preference)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.preference)
                do { try clearNotificationStorage() }
                catch {
                    storageUnavailable = true
                    log.error("Could not remove the notification key or receipts.")
                }
            }
            receivesClips = enabled
            if enabled {
                if token == nil { requestDeviceToken() }
                delivery = .waitingForRegistration
            } else {
                delivery = .ready
            }
            scheduleRefresh()
        } catch {
            if error is SyncError {
                storageUnavailable = true
                delivery = .storageUnavailable
            }
            log.error("Could not change the sent clip setting.")
        }
    }

    func retryDelivery() {
        if token == nil {
            requestDeviceToken()
            if receivesClips && !storageUnavailable && delivery == .registrationFailed {
                delivery = .waitingForRegistration
            }
        }
        scheduleRefresh()
    }

    func clipID(for messageID: String) -> (account: Data, clip: UUID)? {
        guard isAvailable else { return nil }
        do {
            let keychain = try PushKeychain.shared()
            guard let identity = try keychain.identity(),
                  let clip = try keychain.clipID(for: messageID, identity: identity) else { return nil }
            return (identity.accountID, try UUID(syncBytes: clip))
        } catch {
            log.error("Could not read the sent clip.")
            return nil
        }
    }

    private static func allowsAlerts(_ settings: UNNotificationSettings) -> Bool {
        settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
    }

    private func clearIdentityForOtherAccount(_ accountID: Data) {
        do {
            let keychain = try PushKeychain.shared()
            if try keychain.identity()?.accountID != accountID {
                try keychain.clearIdentityAndClaims()
            }
            storageUnavailable = false
        } catch {
            storageUnavailable = true
            log.error("Could not remove the notification key or receipts.")
        }
    }

    private func clearNotificationStorage() throws {
        try PushKeychain().clearIdentityAndClaims()
        storageUnavailable = false
    }

    private func scheduleRefresh() {
        guard let coordinator, let accountID else { return }
        let previous = refreshTask
        previous?.cancel()
        refreshTask = Task { [weak self] in
            await previous?.value
            while let self, !Task.isCancelled {
                let delay: Duration
                do {
                    guard let next = try await self.refresh(coordinator, accountID: accountID) else { return }
                    delay = next
                } catch SyncAccountError.needsPairingAgain {
                    if !Task.isCancelled { self.deactivate() }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.log.error("Could not update the phone’s push registration.")
                    delay = .seconds(Self.minimumRefreshInterval)
                }
                do { try await Task.sleep(for: delay) }
                catch { return }
            }
        }
    }

    private func refresh(_ coordinator: SyncAccountCoordinator, accountID: Data) async throws -> Duration? {
        guard let relay else { return nil }
        let devices = try await coordinator.listDevices()
        try Task.checkCancellation()
        let own = devices.first { $0.id == coordinator.deviceID }

        let settings = await UNUserNotificationCenter.current().notificationSettings()
        try Task.checkCancellation()
        let defaults = UserDefaults.standard
        let optedIn = defaults.data(forKey: Self.preference) == accountID
        if !optedIn { defaults.removeObject(forKey: Self.preference) }
        let identity: PushIdentity?
        if optedIn && Self.allowsAlerts(settings) {
            let key = try await coordinator.pushKey(for: accountID)
            try Task.checkCancellation()
            identity = PushIdentity(accountID: accountID, deviceID: coordinator.deviceID, key: key)
        } else {
            identity = nil
        }
        do {
            let shared = try PushKeychain.shared()
            if let identity {
                if try shared.identity() != identity { try shared.setIdentity(identity) }
            } else {
                try shared.clearIdentityAndClaims()
            }
            storageUnavailable = false
            receivesClips = identity != nil
        } catch {
            storageUnavailable = true
            log.error("Could not update the notification key.")
            receivesClips = false
        }
        let enabled = receivesClips

        let privateKeychain = PushKeychain()
        let stored: Registration?
        do {
            stored = try privateKeychain.load(Registration.self, service: Self.registrationService,
                                              account: Self.registrationAccount)
        } catch {
            storageUnavailable = true
            throw error
        }
        guard let configuredEnvironment = Bundle.main.object(forInfoDictionaryKey: "YankPushAPNSEnvironment") as? String,
              configuredEnvironment == "development" || configuredEnvironment == "production" else {
            throw SyncError.invalidPayload
        }
        let environment = configuredEnvironment == "development" ? "sandbox" : "production"
        let tokenHex = token.map(Wire.hex)
        let matchingRelay = stored.flatMap { registration in
            registration.accountID == accountID && registration.address == relay.text
                && registration.environment == environment && registration.expires > .now
                && (tokenHex == nil || registration.token == tokenHex) ? registration : nil
        }
        if let stored, matchingRelay == nil {
            do { try retireRegistration(stored, keychain: privateKeychain) }
            catch {
                storageUnavailable = true
                throw error
            }
        }
        guard let tokenHex else {
            noteDelivery(optedIn: optedIn, allowsAlerts: Self.allowsAlerts(settings), hasToken: false)
            try await publish(coordinator, own: own, handle: matchingRelay?.handle, receivesClips: enabled)
            return nil
        }
        let current = matchingRelay
        let registration: Registration
        if let current, current.expires.timeIntervalSinceNow > Self.renewalLead {
            registration = current
        } else {
            try await publish(coordinator, own: own, handle: current?.handle, receivesClips: enabled)
            do {
                registration = try await register(relay, accountID: accountID, token: tokenHex, environment: environment,
                                                  renewing: current?.handle)
            } catch SyncHTTPError.notFound where current != nil {
                try privateKeychain.delete(service: Self.registrationService, account: Self.registrationAccount)
                let latest = try await coordinator.listDevices().first { $0.id == coordinator.deviceID }
                try await publish(coordinator, own: latest, handle: nil, receivesClips: false)
                registration = try await register(relay, accountID: accountID, token: tokenHex,
                                                  environment: environment, renewing: nil)
            } catch { throw error }
            do {
                try Task.checkCancellation()
                try privateKeychain.store(registration, service: Self.registrationService, account: Self.registrationAccount)
            } catch {
                if registration.handle != current?.handle { retireUnstoredRegistration(registration) }
                if !Task.isCancelled { storageUnavailable = true }
                throw error
            }
        }
        let latest = try await coordinator.listDevices().first { $0.id == coordinator.deviceID }
        try await publish(coordinator, own: latest, handle: registration.handle, receivesClips: enabled)
        do { try PushKeychain.shared().pruneClaims() }
        catch { log.error("Could not remove expired notification receipts.") }
        noteDelivery(optedIn: optedIn, allowsAlerts: Self.allowsAlerts(settings), hasToken: true)
        return .seconds(max(Self.minimumRefreshInterval, registration.expires.timeIntervalSinceNow - Self.renewalLead))
    }

    private func noteDelivery(optedIn: Bool, allowsAlerts: Bool, hasToken: Bool) {
        if storageUnavailable {
            delivery = .storageUnavailable
        } else if optedIn && !allowsAlerts {
            delivery = .notificationsOff
        } else if optedIn && allowsAlerts && !hasToken {
            delivery = registrationDidFail ? .registrationFailed : .waitingForRegistration
        } else {
            delivery = .ready
        }
    }

    private func publish(_ coordinator: SyncAccountCoordinator, own: SyncDeviceRecord?, handle: Data?,
                         receivesClips: Bool) async throws {
        try Task.checkCancellation()
        let shouldShow = handle != nil && receivesClips
        guard own?.pushHandle.value != handle || (own?.receivesClips?.value ?? false) != shouldShow else { return }
        let profile = try SyncDeviceProfile(name: own?.name.value ?? UIDevice.current.name, platform: .iOS,
                                            pushHandle: handle, receivesClips: shouldShow)
        try await coordinator.updateDevice(profile)
        onDeviceChange?()
    }

    private func retireUnstoredRegistration(_ registration: Registration) {
        do {
            try queueRevocation(registration, keychain: PushKeychain())
            retryPendingRevocations()
        } catch {
            log.error("Could not save a pending push registration removal.")
            Task {
                do { try await revoke(registration) }
                catch { log.notice("The relay could not revoke the phone’s push registration.") }
            }
        }
    }

    private func revoke(_ registration: Registration) async throws {
        guard registration.expires > .now else { return }
        let address = try SyncServerAddress(registration.address)
        guard let url = URL(string: address.text + "/v1/register") else { throw SyncHTTPError.invalidRequest }
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Wire.base64URL(registration.handle), forHTTPHeaderField: "Yank-Handle")
        request.httpBody = try JSONEncoder().encode(["token": registration.token,
                                                     "environment": registration.environment])
        let response = try await transport.send(request)
        guard (200..<300).contains(response.status) || response.status == 404 else {
            throw SyncHTTPError.unexpectedStatus(response.status)
        }
    }

    private func register(_ relay: SyncServerAddress, accountID: Data, token: String, environment: String,
                          renewing handle: Data?)
        async throws -> Registration {
        guard let url = URL(string: relay.text + "/v1/register") else { throw SyncHTTPError.invalidRequest }
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["token": token, "environment": environment])
        if let handle { request.setValue(Wire.base64URL(handle), forHTTPHeaderField: "Yank-Handle") }
        let response = try await transport.send(request)
        if response.status == 404 { throw SyncHTTPError.notFound }
        guard response.status == 200 else { throw SyncHTTPError.unexpectedStatus(response.status) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let result = try decoder.decode(RelayResponse.self, from: response.body)
        guard let registered = Wire.readBase64URL(result.handle, count: Wire.keySize),
              result.expires > .now, handle == nil || registered == handle else { throw SyncHTTPError.invalidResponse }
        return Registration(accountID: accountID, address: relay.text, token: token, environment: environment,
                            handle: registered, expires: result.expires)
    }
}
