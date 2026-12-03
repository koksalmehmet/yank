// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum DebugSyncSettings {
    static var openAtLaunch: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-YankDebugOpenSettings") || fixture != nil
        #else
        false
        #endif
    }

    static var usesFixture: Bool {
        #if DEBUG
        fixture != nil
        #else
        false
        #endif
    }

    #if DEBUG
    static let fixture: DebugSyncFixture? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(where: { $0 == "-YankDebugSyncFixture" || $0 == "-sync-fixture" }) else {
            return nil
        }
        let fixture = arguments.dropFirst(flag + 1).first.flatMap { name in
            let prefix = "sync."
            return DebugSyncFixture(rawValue: name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name)
        }
        #if os(iOS)
        return fixture ?? .route
        #else
        return fixture
        #endif
    }()
    #endif
}

#if DEBUG
enum DebugSyncFixture: String, CaseIterable {
    case route
    case routeJoin = "route.join"
    case routeRecovery = "route.recovery"
    case addressWithoutScheme = "route.no-scheme"
    case addressError = "route.error.address"
    case invalidAddressError = "route.error.invalid-address"
    case offlineError = "route.error.offline"
    case unreachableError = "route.error.unreachable"
    case tokenError = "route.error.token"
    case pairingCodeError = "route.error.pairing-code"
    case recoveryKeyError = "route.error.recovery-key"
    case noAccountError = "route.error.no-account"
    case off, icloud
    case icloudWaiting = "icloud.waiting"
    case switchICloud = "switch-route.icloud"
    case switchServer = "switch-route.server"
    case connected
    case problem = "connected.problem"
    case removed = "connected.removed"
    #if os(iOS)
    case connectedSyncing = "connected.syncing"
    case connectedOffline = "connected.waiting-for-network"
    case connectedFrozen = "connected.frozen"
    case iCloudSyncing = "icloud.syncing"
    case iCloudSignedOut = "icloud.signed-out"
    case iCloudProblem = "icloud.problem"
    case iCloudUnavailable = "icloud.unavailable"
    case addDeviceApproved = "add-device.approved"
    case keyCancelling = "change-key.cancelling"
    #endif
    case longValues = "connected.long-values"
    case addDevice = "add-device"
    case addDeviceExpired = "add-device.expired"
    case addDeviceExpiring = "add-device.expiring"
    case addDeviceMismatch = "add-device.mismatch"
    case join
    case joinNoAnswer = "join.no-answer"
    case removeDevice = "remove-device"
    case keyProgress = "change-key.progress"
    case keyRetired = "change-key.retired"
    case keyFailed = "change-key.failed"
    case recoveryKey = "recovery-key"
    case recoveryReopened = "recovery-key.reopened"
    #if os(iOS)
    case scan
    case scanDenied = "scan.denied"
    case scanInvalid = "scan.invalid"
    #endif
    case settingsNarrow = "settings.375"
    case connectedNarrow = "connected.375"
    case joinNarrow = "join.375"
    case recoveryNarrow = "recovery-key.375"

    static let now = Date(timeIntervalSince1970: 1_763_130_720)
    static let server = "https://sync.example.org"

    var syncRoute: SyncRoute {
        switch self {
        case .off: .off
        case .icloud, .icloudWaiting, .switchICloud: .icloud
        default: .yourServer
        }
    }

    var isConnected: Bool {
        switch self {
        case .switchServer, .connected, .connectedNarrow, .problem, .longValues, .addDevice, .addDeviceExpired,
             .addDeviceExpiring, .addDeviceMismatch, .removeDevice, .keyProgress, .keyRetired, .keyFailed,
             .recoveryReopened, .recoveryNarrow:
            true
        default:
            false
        }
    }

    var codes: DebugSyncCodes? {
        do { return try DebugSyncCodes() }
        catch { return nil }
    }
}

struct DebugSyncCodes {
    let pairing: String
    let recovery: String
    let confirmation: String

    init() throws(SyncError) {
        let sync = YankSync(primitives: AppleSyncPrimitives())
        let offer = try sync.makePairingOffer(address: try SyncServerAddress(DebugSyncFixture.server),
                                              now: UInt64(DebugSyncFixture.now.timeIntervalSince1970))
        pairing = YankSyncPresentation.groupedCode(offer.code)
        let seed = try Code.pack(Code.read("4F7K 9QXD 2M8T W3HC 5RNB 7YJ2 K6PV 8ZDA", count: 32))
        recovery = try YankSyncPresentation.groupedCode(sync.recoveryKey(seed: seed))
        confirmation = try Self.code("K7QM 2XD9 TRW4", count: 12, check: 1, label: "confirm-check", sync: sync)
    }

    static func mistyped(_ code: String) -> String {
        code.dropLast() + (code.last == "0" ? "1" : "0")
    }

    private static func code(_ body: String, count: Int, check: Int, label: String, sync: YankSync) throws(SyncError) -> String {
        let digits = try Code.read(body, count: count)
        return try YankSyncPresentation.groupedCode(sync.checkedCode(
            Code.pack(digits), characters: count, checkLabel: label, checkCount: check
        ))
    }
}
#endif
