// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

extension ServerSyncController {
    convenience init(store: ClipboardStore, settings: SettingsManager, launcher: any LauncherLibrarySyncStore,
                     memory: any HistoryMemorySyncStore,
                     directory: URL, vault: any SyncSeedVault, deviceKeys: any SyncDeviceKeyStore,
                     grants: any SyncGrantStore, requestHeaders: KeychainSyncRequestHeaderStore) {
        self.init(store: store, settings: SettingsSyncBridge(settings: settings, store: store),
                  directory: directory, vault: vault, deviceKeys: deviceKeys, grants: grants,
                  requestHeaders: requestHeaders, deviceDescription: "Mac", deviceProfile: { () throws(SyncError) -> SyncDeviceProfile in
            let name = Host.current().localizedName
            return try SyncDeviceProfile(name: name.flatMap { $0.isEmpty ? nil : $0 } ?? "This Mac", platform: .macOS)
        }, makeLauncher: { _ in launcher }, makeMemory: { _ in memory })
    }
}
