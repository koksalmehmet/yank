// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct AppGroupContainer: Sendable {
    static let identifier = "group.com.thepatientzero.yank"

    let url: URL

    static func live(fileManager: FileManager = .default) -> AppGroupContainer? {
        guard let url = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: identifier
        ) else { return nil }
        return AppGroupContainer(url: url)
    }

    var keyboardProjectionURL: URL {
        url.appendingPathComponent(KeyboardHistoryProjection.filename)
    }

    var pinnedWidgetProjectionURL: URL {
        url.appendingPathComponent(PinnedWidgetProjection.filename)
    }

    var appLockStateURL: URL {
        url.appendingPathComponent(AppLockSharedState.filename)
    }

    var launcherLibraryDirectory: URL {
        url.appendingPathComponent("LauncherLibrary", isDirectory: true)
    }

    var shareInbox: ShareCaptureInbox { ShareCaptureInbox(rootURL: url) }
}
