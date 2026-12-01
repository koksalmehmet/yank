// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension SyncRoute {
    var label: String {
        switch self {
        case .off: "Off"
        case .icloud: "iCloud"
        case .yourServer: "Your server"
        }
    }
}

enum SyncWay: String, CaseIterable {
    case newAccount = "New account"
    case joinWithCode = "Join with a code"
    case useRecoveryKey = "Use recovery key"

    var action: String {
        switch self {
        case .newAccount: "Create Account"
        case .joinWithCode: "Continue"
        case .useRecoveryKey: "Join Account"
        }
    }

    var field: ServerSyncSetupIssue.Field {
        switch self {
        case .newAccount: .token
        case .joinWithCode: .pairingCode
        case .useRecoveryKey: .recoveryKey
        }
    }

    var fieldTitle: String {
        switch self {
        case .newAccount: "Enrolment token"
        case .joinWithCode: "Pairing code"
        case .useRecoveryKey: "Recovery key"
        }
    }
}
