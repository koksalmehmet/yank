// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Write and sync a reduced history limit only after confirmation.
@MainActor
@Observable
final class HistoryLimitConfirmation {
    private(set) var pendingTier: HistoryLimit?

    var isConfirming: Bool { pendingTier != nil }

    /// Returns a tier only when the change can be applied immediately.
    func select(
        _ tier: HistoryLimit,
        current: HistoryLimit,
        items: [ClipboardItem]?
    ) -> HistoryLimit? {
        switch HistoryLimitChange.requested(tier, current: current, items: items) {
        case .unchanged:
            return nil
        case .apply(let tier):
            pendingTier = nil
            return tier
        case .confirm(let tier):
            pendingTier = tier
            return nil
        }
    }

    func confirm() -> HistoryLimit? {
        defer { pendingTier = nil }
        return pendingTier
    }

    func cancel() {
        pendingTier = nil
    }
}
