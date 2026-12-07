// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Apply retention here because the settings view observes changes only while it is visible.
@MainActor
final class IOSSyncedSettingsBridge: SyncedSettingsStore {
    private let settings: IOSSettings
    private weak var store: ClipStore?

    init(settings: IOSSettings, store: ClipStore) {
        self.settings = settings
        self.store = store
    }

    /// Treat the setting as absent when the App Group is unavailable.
    var syncedSettings: SyncedSettings? {
        guard !settings.storageUnavailable else { return nil }
        return settings.syncedSettings
    }

    func applySyncedSettings(_ syncedSettings: SyncedSettings) {
        settings.adoptHistoryLimit(syncedSettings)
        store?.enforceRetentionAndLimit()
    }

    /// Treat the fields as absent when the App Group is unavailable.
    var syncedFields: SyncedSettingFields {
        settings.storageUnavailable ? SyncedSettingFields() : settings.syncedFields
    }

    func applySyncedFields(_ fields: SyncedSettingFields) {
        guard !settings.storageUnavailable else { return }
        settings.adoptSyncedFields(fields)
    }
}
