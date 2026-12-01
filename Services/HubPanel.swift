// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

struct HubSyncSummary: Equatable {
    var status: SyncStatus
    var failureKind: SyncFailureKind?
    var waitingCount: Int
    var clipsReceived: Int?

    static let off = HubSyncSummary(
        status: .localOnly(reason: .disabled), failureKind: nil, waitingCount: 0, clipsReceived: nil
    )

    var isActive: Bool {
        if case .localOnly = status { return false }
        return true
    }

    var isSyncing: Bool { status == .syncing }

    var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    var hasProblem: Bool { isFailed || waitingCount > 0 }

    /// Show account failures without delay because they require user action.
    var needsImmediateAttention: Bool {
        isFailed && (failureKind == .signedOut || failureKind == .accountRestricted)
    }

    var problemLine: String? {
        SyncCopy.problemLine(status: status, waitingCount: waitingCount)
    }

    /// The failure actions the menu offers besides "Sync now" (which already is "Try again").
    var offersOpenSettings: Bool {
        isFailed && SyncCopy.actions(for: failureKind).contains(.openSettings)
    }
}

@MainActor
struct HubPrimaryPanel {
    let isPaused: Bool
    let ignoreNextCopyArmed: Bool
    let isPasteSequenceActive: Bool
    let canRepeatPasteSequence: Bool
    let sync: HubSyncSummary
    let launcherShortcut: ShortcutCandidate?
    let clipboardShortcut: ShortcutCandidate
    let onOpenHistory: @MainActor (NSRunningApplication?) -> Void
    let onOpenLauncher: (@MainActor (NSRunningApplication?) -> Void)?
    let onTogglePasteSequence: @MainActor () -> Void
    let onRepeatPasteSequence: @MainActor (NSRunningApplication?) -> Void
    let onTogglePause: @MainActor () -> Void
    let onIgnoreNextCopy: @MainActor () -> Void
    let onFixShortcut: (@MainActor () -> Void)?
    let onSettings: @MainActor () -> Void
    let onSyncNow: @MainActor () -> Void
    let onSyncOpenSettings: @MainActor () -> Void
    let onAllowSleep: (@MainActor () -> Void)?
}
