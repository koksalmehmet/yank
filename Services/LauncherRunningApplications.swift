// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

extension NSRunningApplication: LauncherApplicationTerminator {}

@MainActor
enum LauncherRunningApplications {
    typealias Snapshot = (application: NSRunningApplication, metadata: LauncherQuitApplications.Application)

    static var snapshot: [Snapshot] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.processIdentifier > 0,
                  let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent
                    ?? app.bundleIdentifier else { return nil }
            return (
                app,
                .init(processIdentifier: app.processIdentifier, bundleIdentifier: app.bundleIdentifier,
                      bundleURL: app.bundleURL, name: name, isRegular: app.activationPolicy == .regular)
            )
        }
    }

    static func quitItems(from snapshot: [Snapshot]) -> [LauncherItem] {
        let appsByPID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.metadata.processIdentifier, $0.application) })
        return LauncherQuitApplications.rows(
            for: snapshot.map(\.metadata), excluding: NSRunningApplication.current.processIdentifier
        ).compactMap { command, metadata in
            guard let app = appsByPID[metadata.processIdentifier] else { return nil }
            return LauncherItem(command: command, icon: .application(metadata.bundleURL),
                                content: .quitApplication(app, name: metadata.name))
        }
    }

    static func quit(_ app: NSRunningApplication, action: LauncherCommand.Action) -> Bool {
        guard !app.isTerminated, app.activationPolicy == .regular,
              app.processIdentifier != NSRunningApplication.current.processIdentifier else { return false }
        return LauncherQuitApplications.run(action, using: app)
    }
}
