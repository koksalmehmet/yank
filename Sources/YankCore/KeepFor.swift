// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The one retention setting, "Keep clips for". It replaces the count limit and the separate
/// auto-delete window. The raw value is the window in minutes, the unit synced settings already
/// carry, and zero keeps clips until the person deletes them.
public enum KeepFor: Int, CaseIterable, Codable, Sendable {
    case week = 10_080
    case month = 43_200
    case quarter = 129_600
    case year = 525_600
    case forever = 0

    /// What a new install starts with.
    public static let defaultChoice = KeepFor.month

    /// The most unsaved clips a store holds however long the window is. It bounds storage and
    /// memory now that no count limit is chosen; Saved items and protected clips do not count.
    public static let clipCeiling = 10_000

    /// The window in minutes, as synced settings store it. Zero is forever.
    public var minutes: Int { rawValue }

    /// The name the setting shows.
    public var label: String {
        switch self {
        case .week: "1 week"
        case .month: "1 month"
        case .quarter: "3 months"
        case .year: "1 year"
        case .forever: "Forever"
        }
    }

    /// The choice that carries an earlier window forward without deleting anything the earlier
    /// window kept: zero and any window longer than a year become Forever, and every other
    /// window rounds up to the next choice. Use it for a stored value and for a value another
    /// device or an older build synced.
    public static func migrated(fromMinutes minutes: Int) -> KeepFor {
        guard minutes > 0 else { return .forever }
        return allCases.filter { $0 != .forever }.first { $0.minutes >= minutes } ?? .forever
    }

    /// Whether choosing `next` after `self` could delete clips this choice keeps.
    public func isShortened(by next: KeepFor) -> Bool {
        guard next != self, next != .forever else { return false }
        return self == .forever || next.minutes < minutes
    }
}

public extension SyncedSettings {
    /// Settings that publish a "Keep clips for" choice. The count limit is no longer chosen, so the
    /// record carries the largest value builds that predate it understand.
    init(keepFor: KeepFor, updatedAt: Date) {
        self.init(historyLimit: .unlimited, retentionMinutes: keepFor.minutes, updatedAt: updatedAt)
    }

    /// The choice these settings carry, or `nil` when the record has no retention opinion.
    var keepFor: KeepFor? {
        retentionMinutes.map(KeepFor.migrated(fromMinutes:))
    }
}
