// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

@MainActor
struct LauncherClipExclusions {
    let bundleIDs: Set<String>
    let appNames: Set<String>
    let hasUnresolved: Bool

    func allows(_ clip: ClipboardItem) -> Bool {
        clip.type == .text && allowsSource(of: clip)
    }

    func allowsSource(of clip: ClipboardItem) -> Bool {
        guard !hasUnresolved, !clip.isDeleted else { return false }
        guard let source = clip.sourceApp, !source.isEmpty else { return bundleIDs.isEmpty }
        let folded = source.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return !bundleIDs.contains(source.lowercased()) && !appNames.contains(folded)
    }

    func allowsMemory(appName: String?, bundleID: String?) -> Bool {
        if let bundleID, !bundleID.isEmpty {
            if bundleIDs.contains(bundleID) { return false }
            if let appName, !appName.isEmpty {
                let folded = appName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                if appNames.contains(folded) { return false }
            }
            return true
        }
        guard !hasUnresolved else { return false }
        guard let appName, !appName.isEmpty else { return bundleIDs.isEmpty }
        let folded = appName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return !bundleIDs.contains(appName.lowercased()) && !appNames.contains(folded)
    }

    static func resolvedAppNames(for bundleID: String) -> Set<String> {
        let workspace = NSWorkspace.shared
        let running = workspace.runningApplications
        let suggested = suggestedExclusions.filter { $0.bundleID == bundleID }.map(\.name)
        let active = running.filter { $0.bundleIdentifier == bundleID }.compactMap(\.localizedName)
        let installed = workspace.urlsForApplications(withBundleIdentifier: bundleID).flatMap { url in
            let bundle = Bundle(url: url)
            return [url.deletingPathExtension().lastPathComponent,
                    FileManager.default.displayName(atPath: url.path),
                    bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                    bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String].compactMap { $0 }
        }
        return Set((suggested + active + installed).map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        })
    }

    init(_ bundleIDs: Set<String>) {
        self.bundleIDs = bundleIDs
        let nameGroups = bundleIDs.map { Self.resolvedAppNames(for: $0) }
        hasUnresolved = nameGroups.contains(where: \.isEmpty)
        appNames = Set(nameGroups.joined())
    }
}
