// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public enum SyncRoute: String, CaseIterable, Sendable {
    case off, icloud, yourServer

    public init(stored: String?, legacyICloudEnabled: Bool) {
        self = stored.flatMap(Self.init(rawValue:)) ?? (legacyICloudEnabled ? .icloud : .off)
    }
}

public enum YankSyncPresentation {
    public struct Status: Equatable, Sendable {
        public let headline: String
        public let reason: String?
        public let isProblem: Bool

        init(_ headline: String, reason: String? = nil, isProblem: Bool = false) {
            self.headline = headline
            self.reason = reason
            self.isProblem = isProblem
        }
    }

    public static let removed = "This Mac is no longer in the account."
    public static let removedDetail = "Your clips are still on this Mac."
    /// A server that asks for approval keeps a new device out until a signed-in device allows it.
    public static let deviceNotApproved = "This device is waiting for approval. Approve it on one of your other devices, then try again."

    public static func status(_ state: SyncEngineStatus, lastSynced: Date?, now: Date,
                              locale: Locale = .current) -> Status {
        switch state {
        case .idle, .waiting:
            guard let lastSynced else { return Status("Syncing…") }
            if now.timeIntervalSince(lastSynced) >= 60 {
                let formatter = RelativeDateTimeFormatter()
                formatter.locale = locale
                formatter.dateTimeStyle = .named
                return Status("Synced \(formatter.localizedString(for: lastSynced, relativeTo: now))")
            }
            return Status("Synced just now")
        case .syncing:
            return Status("Syncing…")
        case .waitingForNetwork:
            return Status("Waiting for the network")
        case .frozen:
            return Status("Paused while another device changes the key")
        case .failed(let failure):
            return Status("Sync problem", reason: failureReason(failure), isProblem: true)
        case .needsPairingAgain:
            return Status(removed, isProblem: true)
        }
    }

    public static func failureReason(_ error: SyncEngineError) -> String {
        switch error {
        case .http(.network), .http(.unreachable), .fileDownload(.unreachable), .http(.internalServer), .http(.badGateway):
            "Can’t reach the server"
        case .incompatibleServer:
            "This version of Yank cannot sync with your server."
        case .record, .file, .fileDownload, .recordTooLarge, .fileTooLarge, .adapter:
            "Some records could not sync. Yank will try again."
        default:
            "Sync with your server failed. Try again."
        }
    }

    public static func groupedCode(_ code: String) -> String {
        let characters = Array(compactCode(code))
        let groupSize = 4
        return stride(from: 0, to: characters.count, by: groupSize).map {
            String(characters[$0..<min($0 + groupSize, characters.count)])
        }.joined(separator: " ")
    }

    public static func qrText(address: String, code: String) -> String {
        "yank-pair:\(address)#\(compactCode(code))"
    }

    private static func compactCode(_ code: String) -> String {
        code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    }
}
