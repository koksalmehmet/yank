// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension ServerSyncController {
    convenience init(store: ClipboardStore, settings: SettingsManager, launcher: any LauncherLibrarySyncStore,
                     memory: any HistoryMemorySyncStore, saved: any SavedSyncStore, notices: any NoticeSyncStore,
                     directory: URL, vault: any SyncSeedVault, deviceKeys: any SyncDeviceKeyStore,
                     grants: any SyncGrantStore, requestHeaders: KeychainSyncRequestHeaderStore) {
        self.init(store: store, settings: SettingsSyncBridge(settings: settings, store: store),
                  directory: directory, vault: vault, deviceKeys: deviceKeys, grants: grants,
                  requestHeaders: requestHeaders, deviceDescription: "Mac", deviceProfile: { () throws(SyncError) -> SyncDeviceProfile in
            try SyncDeviceProfile(name: ThisMac.name, platform: .macOS)
        }, makeLauncher: { _ in launcher }, makeMemory: { _ in memory },
                  makeSaved: { _ in saved }, makeNotices: { _ in notices })
    }
}
