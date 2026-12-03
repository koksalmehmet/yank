// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension Notification.Name {
    static let yankIgnoreNextChange = Notification.Name("yankIgnoreNextChange")
    static let yankHotkeyChanged = Notification.Name("yankHotkeyChanged")
    static let yankLauncherHotkeyChanged = Notification.Name("yankLauncherHotkeyChanged")
    static let yankMenuBarVisibilityChanged = Notification.Name("yankMenuBarVisibilityChanged")
    static let yankMenuBarIconStyleChanged = Notification.Name("yankMenuBarIconStyleChanged")
    static let yankSpotlightIndexingChanged = Notification.Name("yankSpotlightIndexingChanged")
    static let yankHistoryMemoryChanged = Notification.Name("yankHistoryMemoryChanged")
    static let yankReconciledStoreDidChange = Notification.Name("yankReconciledStoreDidChange")
    static let yankAITaggingChanged = Notification.Name("yankAITaggingChanged")
    static let yankCaptureSettingsChanged = Notification.Name("yankCaptureSettingsChanged")
    static let yankSyncPreferenceChanged = Notification.Name("yankSyncPreferenceChanged")
    static let yankDidCapture = Notification.Name("yankDidCapture")
    static let yankUpdateStateChanged = Notification.Name("yankUpdateStateChanged")
    /// Posted whenever the sync status, its failure cause or the waiting-clip list changes.
    static let yankSyncStatusChanged = Notification.Name("yankSyncStatusChanged")
    /// Posted by Settings and the menu bar to request an immediate sync.
    static let yankSyncNowRequested = Notification.Name("yankSyncNowRequested")
    /// Posted by Settings to stop waiting for clips that cannot upload; carries `SyncNotificationKey.clipIDs`.
    static let yankKeepClipsLocalRequested = Notification.Name("yankKeepClipsLocalRequested")
    static let yankMCPServerPreferenceChanged = Notification.Name("yankMCPServerPreferenceChanged")
    static let yankShelfDidChange = Notification.Name("yankShelfDidChange")
    static let yankAppLockDidLock = Notification.Name("yankAppLockDidLock")
}

enum SyncNotificationKey {
    static let clipIDs = "clipIDs"
}
