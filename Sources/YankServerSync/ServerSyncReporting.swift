// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankCore
import YankSync
#endif

@MainActor
public final class ServerSyncSession {
    public let engine: SyncEngine
    private let reporting: ServerSyncReporting

    public init(client: SyncServerClient, keys: AccountKeys, sync: YankSync, state: SyncState,
                store: any SyncableStore, clips: ClipsAdapter, adapters: [any SyncCollectionAdapter])
        throws(SyncEngineError) {
        reporting = ServerSyncReporting(store: store, clips: clips)
        engine = try SyncEngine(client: client, keys: keys, sync: sync, state: state, adapters: [clips] + adapters)
    }

    @discardableResult
    public func syncOnce() async throws(SyncEngineError) -> SyncPassResult {
        reporting.started()
        do {
            let result = try await engine.syncOnce()
            reporting.completed(result)
            return result
        } catch {
            reporting.failed(Self.failureMessage(error))
            throw error
        }
    }

    public nonisolated static func failureMessage(_ error: SyncEngineError) -> String {
        switch error {
        case .http(.network), .http(.unreachable), .fileDownload(.unreachable), .http(.badGateway), .http(.internalServer):
            "Can’t reach the server"
        case .incompatibleServer:
            "This version of Yank cannot sync with your server."
        case .http(.rateLimited):
            "The server is busy. Yank will try again."
        case .cancelled, .http(.cancelled):
            "Sync with your server was interrupted."
        case .http(.deviceNotApproved):
            YankSyncPresentation.deviceNotApproved
        default:
            "Sync with your server failed. Try again."
        }
    }
}

@MainActor
final class ServerSyncReporting {
    private let store: any SyncableStore
    private let clips: ClipsAdapter

    init(store: any SyncableStore, clips: ClipsAdapter) {
        self.store = store
        self.clips = clips
    }

    func started() {
        store.markSyncStarted()
    }

    @discardableResult
    func completed(_ result: SyncPassResult) -> Date? {
        var waiting: [UUID: SyncWaitingReason] = [:]
        for issue in result.issues where issue.id.collection == .clips {
            guard let id = try? UUID(syncBytes: issue.id.id) else { continue }
            waiting[id] = waitingReason(issue.error)
        }
        clips.reportWaiting(waiting)
        if result.retirement != nil {
            failed("Pair this device again to reconnect to your sync server.")
        } else if !result.issues.isEmpty {
            let hasSizeLimit = result.issues.contains {
                switch $0.error {
                case .fileTooLarge, .recordTooLarge, .http(.tooLarge): true
                default: false
                }
            }
            let outOfSpace = result.issues.contains { $0.error == .http(.quotaExceeded) }
            if outOfSpace {
                failed("Your server is out of space. Free some up or raise its limit to keep syncing.")
            } else if hasSizeLimit {
                failed("An item couldn’t sync because it exceeds your server’s size limit.")
            } else {
                failed("Some records could not sync. Yank will try again.")
            }
        } else {
            store.markSyncedSettingsRead()
            let date = Date()
            store.markSyncSucceeded(at: date)
            return date
        }
        return nil
    }

    func failed(_ message: String) {
        if let reporter = store as? any SyncIssueReporting {
            reporter.markSyncFailure(SyncFailure(kind: .other, detail: message))
        } else {
            store.markSyncFailed(message)
        }
    }

    private func waitingReason(_ error: SyncEngineError) -> SyncWaitingReason {
        switch error {
        case .fileTooLarge, .recordTooLarge, .http(.tooLarge), .http(.quotaExceeded): .serverLimit
        case .fileDownload, .http(.notFound): .serverFileUnavailable
        case .adapter(.inputOutput): .contentFileMissing
        default: .contentInvalid
        }
    }
}
