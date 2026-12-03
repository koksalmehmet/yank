// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if DEBUG
import Foundation

@MainActor
final class IOSDebugSyncActions {
    struct Setup {
        let way: SyncWay
        let address: String
        let credential: String
    }

    enum Press: String {
        case syncNow, addDevice, removeDevice, changeKey, savedIt, rejoin, turnOff, receiveClips
    }

    static let shared = IOSDebugSyncActions(arguments: ProcessInfo.processInfo.arguments)
    static let pressDelay: Duration = .milliseconds(300)

    var setup: Setup?
    var press: Press?
    var confirmation: String?
    var selectedServer = false

    private init(arguments: [String]) {
        guard arguments.contains("-YankDebugOpenSettings"), !DebugSyncSettings.usesFixture else { return }

        if let index = arguments.firstIndex(of: "-YankDebugSyncSetup"), arguments.count - index >= 4 {
            let way: SyncWay? = switch arguments[index + 1] {
            case "new": .newAccount
            case "join": .joinWithCode
            case "recovery": .useRecoveryKey
            default: nil
            }
            if let way {
                setup = Setup(way: way, address: arguments[index + 2], credential: arguments[index + 3])
            }
        }
        if let index = arguments.firstIndex(of: "-YankDebugSyncPress"), arguments.indices.contains(index + 1) {
            press = Press(rawValue: arguments[index + 1])
        }
        if let index = arguments.firstIndex(of: "-YankDebugSyncConfirm"), arguments.indices.contains(index + 1) {
            confirmation = arguments[index + 1]
        }
    }
}
#endif
