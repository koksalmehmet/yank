// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CoreServices

actor LauncherShortcuts {
    private static let location = URL(fileURLWithPath: "/System/Library/CoreServices/Shortcuts Events.app")
    private static let suite: AEEventClass = 0x73726374
    private static let runEvent: AEEventID = 0x72756E20

    func scan(ask: Bool) async -> [LauncherIntegration.Result] {
        guard !Task.isCancelled else { return [] }
        do {
            guard let app = try await application() else { return [] }
            guard let events = LauncherAppleEvents(application: app, target: .shortcuts) else { return [] }
            try events.authorize(ask: ask)
            let shortcuts = try LauncherAppleEvents.all(Self.suite)
            let ids = LauncherAppleEvents.elements(try events.get(DescType(pID), of: shortcuts))
            var results: [LauncherIntegration.Result] = []
            for id in ids {
                guard let identifier = id.stringValue else { continue }
                let shortcut = try LauncherAppleEvents.identified(Self.suite, by: id)
                let title: String
                do {
                    guard let name = try events.get(DescType(pName), of: shortcut)?.stringValue,
                          !name.isEmpty else { continue }
                    title = name
                } catch let error as LauncherAppleEvents.Failure where error.status == errAENoSuchObject {
                    continue
                }
                results.append(LauncherIntegration.shortcuts.result(
                    id: identifier, title: title, symbol: "square.stack", action: .run
                ) { await self.run(identifier) })
            }
            return results
        } catch is CancellationError {
            return []
        } catch {
            noteFailure(error)
            return []
        }
    }

    func run(named name: String) async throws {
        let matches = await scan(ask: true).filter { $0.command.title.localizedCaseInsensitiveCompare(name) == .orderedSame }
        try Task.checkCancellation()
        guard !matches.isEmpty else {
            throw YankPlanError("Could not find that shortcut. Check its name and allow Shortcuts access in System Settings.")
        }
        guard matches.count == 1, let match = matches.first else {
            throw YankPlanError("More than one shortcut has that name.")
        }
        guard await run(match.command.id.name) else {
            throw YankPlanError("Could not run that shortcut.")
        }
    }

    private func application() async throws -> NSRunningApplication? {
        let target = LauncherAppleEvents.Target.shortcuts
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first {
            return running
        }
        guard !(await YankPermissions.shared.isAutomationDenied(for: target)) else { return nil }
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return try await NSWorkspace.shared.openApplication(at: Self.location, configuration: configuration)
    }

    private func run(_ identifier: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        do {
            guard await SettingsManager.shared.isToolEnabled(.shortcuts),
                  let app = try await application(),
                  let events = LauncherAppleEvents(application: app, target: .shortcuts) else { return false }
            try events.authorize(eventClass: Self.suite, eventID: Self.runEvent)
            let shortcut = try LauncherAppleEvents.identified(Self.suite, by: .init(string: identifier))
            try events.send(Self.runEvent, to: shortcut, eventClass: Self.suite, interact: true)
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    private func noteFailure(_ error: Error) {
        guard (error as? LauncherAppleEvents.Failure)?.denied != true else { return }
        Log.app.warning("Could not communicate with Shortcuts Events.")
    }
}
