// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Write and sync a shorter auto-delete window only after confirmation.
@MainActor
@Observable
final class RetentionConfirmation {
    private(set) var pending: RetentionChange.Pending?

    var isConfirming: Bool { pending != nil }

    /// Returns a window only when the change can be applied immediately.
    func select(
        _ minutes: Int,
        current: Int,
        items: [ClipboardItem]?,
        syncEnabled: Bool,
        now: Date = Date()
    ) -> Int? {
        switch RetentionChange.requested(minutes, current: current, items: items, syncEnabled: syncEnabled, now: now) {
        case .unchanged:
            return nil
        case .apply(let minutes):
            pending = nil
            return minutes
        case .confirm(let minutes, let deleting):
            pending = RetentionChange.Pending(minutes: minutes, deleting: deleting)
            return nil
        }
    }

    func confirm() -> Int? {
        defer { pending = nil }
        return pending?.minutes
    }

    func cancel() {
        pending = nil
    }
}
