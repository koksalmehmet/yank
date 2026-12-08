// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Apply an adopted limit to the store immediately so later clips in the same pull use it.
@MainActor
final class SettingsSyncBridge: SyncedSettingsStore {
    private let settings: SettingsManager
    private let store: ClipboardStore

    init(settings: SettingsManager, store: ClipboardStore) {
        self.settings = settings
        self.store = store
    }

    var syncedSettings: SyncedSettings? { settings.syncedSettings }

    func applySyncedSettings(_ settings: SyncedSettings) {
        self.settings.adoptHistoryLimit(settings)
        // `captureSettings` is `Equatable`, so the later notification hop assigns an equal value
        // and does nothing.
        store.captureSettings = self.settings.captureSettings
    }

    var syncedFields: SyncedSettingFields { settings.syncedFields }

    func applySyncedFields(_ fields: SyncedSettingFields) {
        settings.adoptSyncedFields(fields)
    }
}
