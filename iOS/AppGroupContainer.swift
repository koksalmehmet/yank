// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct AppGroupContainer: Sendable {
    static let identifier = "group.com.thepatientzero.yank"

    private static let keyboardSeenKey = "yank.keyboardSeen"

    let url: URL

    /// Whether the Yank keyboard has been shown at least once. The keyboard sets it; iOS has no way to ask.
    static var keyboardSeen: Bool {
        get { UserDefaults(suiteName: identifier)?.bool(forKey: keyboardSeenKey) ?? false }
        set { UserDefaults(suiteName: identifier)?.set(newValue, forKey: keyboardSeenKey) }
    }

    static func live(fileManager: FileManager = .default) -> AppGroupContainer? {
        guard let url = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: identifier
        ) else { return nil }
        return AppGroupContainer(url: url)
    }

    var keyboardProjectionURL: URL {
        url.appendingPathComponent(KeyboardHistoryProjection.filename)
    }

    var appLockStateURL: URL {
        url.appendingPathComponent(AppLockSharedState.filename)
    }

    var launcherLibraryDirectory: URL {
        url.appendingPathComponent("LauncherLibrary", isDirectory: true)
    }

    var savedDirectory: URL {
        url.appendingPathComponent("Saved", isDirectory: true)
    }

    var noticesDirectory: URL {
        url.appendingPathComponent("Notices", isDirectory: true)
    }

    var shareInbox: ShareCaptureInbox { ShareCaptureInbox(rootURL: url) }
}
