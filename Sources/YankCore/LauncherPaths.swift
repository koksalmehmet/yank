// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum LauncherPaths {
    static let finderPath = "/System/Library/CoreServices/Finder.app"
    private static let unsearchedFolders: Set<String> = ["node_modules", "DerivedData", "Pods", "vendor"]

    static func isLaunchableApplication(_ url: URL, home: URL) -> Bool {
        let url = url.standardizedFileURL
        if url.path == finderPath { return true }
        guard url.pathExtension.lowercased() == "app" else { return false }
        let folders = url.deletingLastPathComponent().pathComponents
        guard !folders.contains(where: isAppBundle) else { return false }
        let roots = [
            ["/", "Applications"],
            ["/", "System", "Applications"],
            ["/", "System", "Library", "CoreServices", "Applications"],
            home.standardizedFileURL.pathComponents + ["Applications"]
        ]
        return roots.contains { folders.starts(with: $0) }
    }

    static func isSearchableFile(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        let folders = components.dropLast()
        return !components.contains(where: isAppBundle)
            && !folders.contains { $0.lowercased() == "library" }
            && !folders.contains { $0.hasPrefix(".") || unsearchedFolders.contains($0) }
    }

    static func folderLabel(for url: URL, home: URL) -> String {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        let home = home.standardizedFileURL.pathComponents
        let components = folder.pathComponents
        guard components.starts(with: home) else { return folder.path }
        return (["~"] + components.dropFirst(home.count)).joined(separator: "/")
    }

    private static func isAppBundle(_ component: String) -> Bool {
        component.lowercased().hasSuffix(".app")
    }
}
