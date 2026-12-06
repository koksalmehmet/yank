// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if DEBUG
import SwiftUI

struct IOSSyncFixtureView: View {
    @State private var store = ClipStore(context: nil, deferHistoryLoad: true)
    @State private var settings = IOSSettings(defaults: nil, defaultsMayBeUnreadable: true)

    let fixture: DebugSyncFixture

    var body: some View {
        SettingsView(store: store, settings: settings, syncSettingsRequest: 1)
            .id(fixture)
    }
}

struct IOSSyncFixtureState {
    let fixture: DebugSyncFixture
    let way: SyncWay
    let address: String
    let credential: String
    let confirmation: String
    let issue: ServerSyncSetupIssue?

    private let codes: DebugSyncCodes
    private let now = DebugSyncFixture.now
    private var pending: SyncRoute?
    private(set) var route: SyncRoute
    private(set) var flow: IOSSyncFlow?
    private(set) var mismatch = false

    init?(_ fixture: DebugSyncFixture) {
        guard let codes = fixture.codes else { return nil }
        self.fixture = fixture
        self.codes = codes
        route = switch fixture {
        case .iCloudSyncing, .iCloudSignedOut, .iCloudProblem, .iCloudUnavailable: .icloud
        default: fixture.syncRoute
        }
        address = switch fixture {
        case .addressWithoutScheme: "sync.example.org"
        case .addressError: "http://sync.example.org"
        case .invalidAddressError: "sync.example.org/path"
        default: DebugSyncFixture.server
        }
        switch fixture {
        case .scan, .scanDenied, .scanInvalid:
            way = .joinWithCode
            credential = ""
        case .routeJoin, .pairingCodeError, .join, .joinNoAnswer, .settingsNarrow, .joinNarrow:
            way = .joinWithCode
            credential = fixture == .pairingCodeError ? DebugSyncCodes.mistyped(codes.pairing) : codes.pairing
        case .routeRecovery, .recoveryKeyError, .noAccountError:
            way = .useRecoveryKey
            credential = fixture == .recoveryKeyError ? DebugSyncCodes.mistyped(codes.recovery) : codes.recovery
        default:
            way = .newAccount
            credential = "enrol-8f31c2d7"
        }
        confirmation = switch fixture {
        case .addDevice, .addDeviceExpired, .addDeviceApproved: codes.confirmation
        case .addDeviceMismatch: DebugSyncCodes.mistyped(codes.confirmation)
        default: ""
        }
        issue = switch fixture {
        case .addressError: .httpsRequired
        case .invalidAddressError: .invalidAddress
        case .offlineError: .offline
        case .unreachableError: .unreachable
        case .tokenError: .init(field: .token, message: "That enrolment token was not accepted.")
        case .pairingCodeError: .init(field: .pairingCode, message: "That pairing code has a mistyped character.")
        case .recoveryKeyError: .init(field: .recoveryKey, message: "That recovery key has a mistyped character.")
        case .noAccountError: .init(field: .recoveryKey, message: "No account found for this key on this server.")
        default: nil
        }

        switch fixture {
        case .switchICloud, .switchServer:
            pending = .off
            flow = .switchRoute(from: route, to: .off)
        case .addDevice, .addDeviceExpired, .addDeviceMismatch, .addDeviceApproved:
            let expires = now.addingTimeInterval(fixture == .addDeviceExpired ? 0 : 582)
            flow = .addDevice(address: DebugSyncFixture.server, code: codes.pairing,
                              expires: expires, now: now, approved: fixture == .addDeviceApproved)
            mismatch = fixture == .addDeviceMismatch
        case .addDeviceExpiring:
            let expires = Date().addingTimeInterval(15)
            flow = .addDevice(address: DebugSyncFixture.server, code: codes.pairing,
                              expires: expires, now: nil, approved: false)
        case .join, .joinNarrow, .joinNoAnswer:
            flow = .join(code: codes.confirmation, expires: now.addingTimeInterval(fixture == .joinNoAnswer ? 0 : 552),
                         now: now)
        case .removeDevice:
            flow = .removeDevice
        case .keyProgress:
            flow = .changeKey(.progress(message: "Encrypting 1,204 of 3,870 items", fraction: 1_204.0 / 3_870))
        case .keyRetired:
            flow = .changeKey(.finishing)
        case .keyCancelling:
            flow = .changeKey(.cancelling)
        case .keyFailed:
            flow = .changeKey(.failed)
        case .recoveryKey, .recoveryReopened, .recoveryNarrow:
            flow = .recovery(address: DebugSyncFixture.server, key: codes.recovery, afterKeyChange: false)
        default:
            break
        }
    }

    var connected: Bool {
        switch fixture {
        case .connectedSyncing, .connectedOffline, .connectedFrozen, .keyCancelling, .addDeviceApproved: true
        default: fixture.isConnected
        }
    }

    var removed: Bool { fixture == .removed }

    var connectedAddress: String {
        fixture == .longValues
            ? "https://clipboard-sync-for-the-long-text-layout.internal.example.org:8443" : DebugSyncFixture.server
    }

    var otherDeviceName: String {
        fixture == .longValues ? "Rotterdam Studio Shared Workstation at the Reception and Shipping Desk" : "Office PC"
    }

    var status: YankSyncPresentation.Status {
        let state: SyncEngineStatus = switch fixture {
        case .problem: .failed(.http(.badGateway))
        case .connectedSyncing: .syncing
        case .connectedOffline: .waitingForNetwork
        case .connectedFrozen: .frozen
        default: .waiting
        }
        return YankSyncPresentation.status(state, lastSynced: now.addingTimeInterval(-120), now: now,
                                           locale: Locale(identifier: "en_US"))
    }

    var iCloudStatus: SyncStatus {
        switch fixture {
        case .iCloudSyncing: .syncing
        case .iCloudSignedOut: .localOnly(reason: .notAuthenticated)
        case .iCloudUnavailable: .localOnly(reason: .notProvisioned)
        case .iCloudProblem: .failed(message: "Can’t reach iCloud")
        default: .healthy(lastSynced: now.addingTimeInterval(-120))
        }
    }

    func validationIssue(way: SyncWay, address: String, credential: String) -> ServerSyncSetupIssue {
        do { _ = try ServerSyncSetupIssue.parseAddress(address) }
        catch { return error }
        if fixture == .offlineError { return .offline }
        if fixture == .unreachableError { return .unreachable }

        let sync = YankSync(primitives: AppleSyncPrimitives())
        switch way {
        case .newAccount:
            return .init(field: .token, message: "That enrolment token was not accepted.")
        case .joinWithCode:
            do {
                _ = try sync.readPairingCode(credential)
                return .unreachable
            } catch {
                return .init(field: .pairingCode, message: "That pairing code has a mistyped character.")
            }
        case .useRecoveryKey:
            do {
                _ = try sync.readRecoveryKey(credential)
                return .init(field: .recoveryKey, message: "No account found for this key on this server.")
            } catch {
                return .init(field: .recoveryKey, message: "That recovery key has a mistyped character.")
            }
        }
    }

    mutating func selectRoute(_ next: SyncRoute) {
        if route == .icloud || (route == .yourServer && connected) {
            pending = next
            flow = .switchRoute(from: route, to: next)
        } else {
            route = next
        }
    }

    mutating func regeneratePairing() {
        mismatch = false
        let expires = Date().addingTimeInterval(582)
        flow = .addDevice(address: DebugSyncFixture.server, code: codes.pairing, expires: expires,
                          now: nil, approved: false)
    }

    mutating func clearMismatch() {
        mismatch = false
    }

    mutating func perform(_ flow: IOSSyncFlow, confirmation: String) {
        switch flow {
        case .switchRoute(_, let destination):
            route = destination
            dismiss()
        case .addDevice:
            mismatch = YankSyncPresentation.groupedCode(confirmation) != codes.confirmation
            if !mismatch { dismiss() }
        case .removeDevice:
            self.flow = .changeKey(.progress(message: "Encrypting 1,204 of 3,870 items", fraction: 1_204.0 / 3_870))
        case .recovery:
            dismiss()
        case .join, .changeKey:
            break
        }
    }

    mutating func dismiss() {
        pending = nil
        flow = nil
    }
}
#endif
