// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherAppSortOrder: String, CaseIterable {
    case mostUsed, recentlyUsed, name

    var title: String {
        switch self {
        case .mostUsed: "Most used"
        case .recentlyUsed: "Recently used"
        case .name: "Name"
        }
    }
}

enum SettingsDefaults {
    static let themeID = AppTheme.amber.id
    static let viewMode: ClipViewMode = .list
    static let density: ClipDensity = .cozy
    static let historyLimit: HistoryLimit = .essential
    static let retentionMinutes = 0
    /// Zero disables auto-delete.
    static let retentionChoices = [0, 60, 240, 720] + [1, 7, 30, 90].map { $0 * SyncedSettings.minutesPerDay }
    static let syncEnabled = false
    static let launcherAppSortOrder: LauncherAppSortOrder = .mostUsed
    static let appLockEnabled = false
    static let appLockTimeout: AppLockTimeout = .defaultChoice

    /// The stored auto-delete window, carrying forward a whole-day choice saved by an older build.
    static func storedRetentionMinutes(in defaults: UserDefaults) -> Int {
        if defaults.object(forKey: SettingsKeys.retentionMinutes) != nil {
            return defaults.integer(forKey: SettingsKeys.retentionMinutes)
        }
        return legacyRetentionMinutes(in: defaults) ?? retentionMinutes
    }

    static func legacyRetentionMinutes(in defaults: UserDefaults) -> Int? {
        guard let days = defaults.object(forKey: SettingsKeys.legacyRetentionDays) as? Int, days >= 0 else { return nil }
        let (minutes, overflow) = days.multipliedReportingOverflow(by: SyncedSettings.minutesPerDay)
        return overflow ? nil : minutes
    }
}
