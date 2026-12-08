// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Brings back saved pages that were never read: once a day after they were saved, and once a week after. What was
/// brought back is remembered on this Mac only, and nothing about it leaves the device.
struct SavedResurfacing {
    private static let key = "savedResurfacingStage"
    private static let delays: [TimeInterval] = [24 * 60 * 60, 7 * 24 * 60 * 60]
    static let limit = 3

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The pages that are due now, oldest first. Each one is marked as brought back, so it is not due again until
    /// its next step.
    func takeDue(from records: [SavedRecord], now: Date = Date()) -> [SavedRecord] {
        var stages = defaults.dictionary(forKey: Self.key) as? [String: Int] ?? [:]
        let due = records.filter { record in
            guard record.kind == .page, record.readIndex == 0 else { return false }
            let stage = stages[record.id.uuidString] ?? 0
            return stage < Self.delays.count && now.timeIntervalSince(record.createdAt) >= Self.delays[stage]
        }.sorted { $0.createdAt < $1.createdAt }.prefix(Self.limit)
        for record in due { stages[record.id.uuidString, default: 0] += 1 }
        defaults.set(stages, forKey: Self.key)
        return Array(due)
    }
}
