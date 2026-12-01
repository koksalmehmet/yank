// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CoreServices
import UniformTypeIdentifiers

struct LauncherApplication: Equatable {
    let bundleID: String
    let title: String
    let url: URL
    var spotlightUseCount = 0
    var spotlightLastUsed: Date?

    var item: LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: .init(provider: LauncherApplications.provider, name: bundleID),
                title: title,
                subtitle: nil,
                keywords: [],
                defaultAction: LauncherAction.open.commandAction,
                otherActions: [LauncherAction.showInFinder.commandAction, LauncherAction.copyPath.commandAction]
            ),
            icon: .application(url),
            application: self
        )
    }
}

@MainActor
final class LauncherApplications {
    nonisolated static let provider = "applications"

    private let query = NSMetadataQuery()
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var observers: [NSObjectProtocol] = []
    private var current: [String: LauncherApplication] = [:]
    private var seedApplications: [LauncherApplication] = []
    private var isGathering = true
    private let onChange: ([LauncherItem], Bool) -> Void

    init(onChange: @escaping ([LauncherItem], Bool) -> Void) {
        self.onChange = onChange
    }

    func start() {
        seedApplications = [Self.finder] + systemApplications()
        update(seedApplications)
        // The indexed-volumes scope returns no apps on macOS 27; this scope returns them all.
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, UTType.applicationBundle.identifier)
        query.operationQueue = .main
        observers = [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate].map { name in
            NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(initialResults: name == .NSMetadataQueryDidFinishGathering) }
            }
        }
        if !query.start() {
            stop()
            Log.app.warning("Could not start the launcher application index.")
            isGathering = false
            onChange(current.values.map(\.item), isGathering)
        }
    }

    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        query.stop()
    }

    private func refresh(initialResults: Bool) {
        query.disableUpdates()
        let applications = query.results.compactMap { result in
            (result as? NSMetadataItem).flatMap(application)
        }
        query.enableUpdates()
        let finishedGathering = isGathering && initialResults
        if finishedGathering { isGathering = false }
        let indexed = applications.filter { $0.bundleID != Self.finder.bundleID || $0.url.path == LauncherPaths.finderPath }
        let indexedIDs = Set(indexed.map(\.bundleID))
        update(indexed + seedApplications.filter { !indexedIDs.contains($0.bundleID) },
               finishedGathering: finishedGathering)
    }

    private func update(_ applications: [LauncherApplication], finishedGathering: Bool = false) {
        let candidates = Dictionary(grouping: applications, by: \.bundleID)
        let next = candidates.compactMapValues { copies -> LauncherApplication? in
            guard let first = copies.first else { return nil }
            guard copies.count > 1 else { return first }
            if let preferred = NSWorkspace.shared.urlForApplication(withBundleIdentifier: first.bundleID),
               let match = copies.first(where: { $0.url.standardizedFileURL == preferred.standardizedFileURL }) {
                return match
            }
            return copies.min { $0.url.path < $1.url.path }
        }
        guard current != next || finishedGathering else { return }
        current = next
        onChange(next.values.map(\.item), isGathering)
    }

    private static let finder = LauncherApplication(
        bundleID: "com.apple.finder", title: "Finder",
        url: URL(fileURLWithPath: LauncherPaths.finderPath, isDirectory: true)
    )

    private func systemApplications() -> [LauncherApplication] {
        let directory = URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        do {
            return try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
            ).compactMap { url in
                guard LauncherPaths.isLaunchableApplication(url, home: home),
                      let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
                return LauncherApplication(bundleID: bundleID, title: url.deletingPathExtension().lastPathComponent, url: url)
            }
        } catch {
            Log.app.warning("Could not list built-in Mac applications for the launcher.")
            return []
        }
    }

    private func application(from item: NSMetadataItem) -> LauncherApplication? {
        // Spotlight gives an app's path; its URL attribute comes back empty.
        guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard LauncherPaths.isLaunchableApplication(url, home: home),
              let bundleID = (item.value(forAttribute: kMDItemCFBundleIdentifier as String) as? String)
                ?? Bundle(url: url)?.bundleIdentifier,
              !bundleID.isEmpty else { return nil }

        let name = (item.value(forAttribute: NSMetadataItemDisplayNameKey) as? String)
            ?? url.lastPathComponent
        let title = name.lowercased().hasSuffix(".app") ? String(name.dropLast(".app".count)) : name
        return LauncherApplication(bundleID: bundleID, title: title, url: url,
                                   spotlightUseCount: max(0, item.value(forAttribute: "kMDItemUseCount") as? Int ?? 0),
                                   spotlightLastUsed: item.value(forAttribute: kMDItemLastUsedDate as String) as? Date)
    }
}
