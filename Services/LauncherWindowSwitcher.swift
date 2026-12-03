// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices
import CryptoKit
import Foundation

actor LauncherWindowSwitcher {
    static let provider = "switchWindows"
    private static let messagingTimeout: Float = 0.1
    private var targets: [LauncherCommand.ID: (pid: pid_t, element: AXUIElement)] = [:]

    func scan(_ applications: [LauncherQuitApplications.Application], excluding ownPID: pid_t) -> [LauncherCommand] {
        var commands: [LauncherCommand] = []
        var nextTargets: [LauncherCommand.ID: (pid_t, AXUIElement)] = [:]
        for app in applications where app.isRegular && app.processIdentifier != ownPID {
            guard !Task.isCancelled, AXIsProcessTrusted() else { return [] }
            let application = AXUIElementCreateApplication(app.processIdentifier)
            guard AXUIElementSetMessagingTimeout(application, Self.messagingTimeout) == .success,
                  let windows = Self.attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] else { continue }
            var nextIndex: [String: Int] = [:]
            for window in windows {
                guard !Task.isCancelled else { return [] }
                guard AXUIElementSetMessagingTimeout(window, Self.messagingTimeout) == .success,
                      let title = Self.attribute(kAXTitleAttribute, of: window) as? String,
                      !title.isEmpty else { continue }
                let digest = SHA256.hash(data: Data(title.utf8))
                let key = "\(app.usageName)/\(Data(digest).base64EncodedString())"
                let index = nextIndex[title, default: 0]
                nextIndex[title] = index + 1
                var id = LauncherCommand.ID(provider: Self.provider, name: "\(key)#\(index)")
                if nextTargets[id] != nil {
                    id = .init(provider: Self.provider, name: "\(id.name)#\(app.processIdentifier)")
                }
                nextTargets[id] = (app.processIdentifier, window)
                commands.append(LauncherCommand(
                    id: id, title: "Switch to \(title)", subtitle: app.name,
                    keywords: ["switch window", app.name], defaultAction: .open, otherActions: [],
                    hasStableIdentity: false
                ))
            }
        }
        targets = nextTargets
        return commands
    }

    func raise(_ id: LauncherCommand.ID) async -> Bool {
        guard AXIsProcessTrusted(), let (pid, window) = targets[id],
              Self.attribute(kAXTitleAttribute, of: window) != nil else { return false }
        let activated = await MainActor.run {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
            if app.isActive { return true }
            let yank = NSApplication.shared
            if yank.isActive { yank.yieldActivation(to: app) }
            return app.activate()
        }
        guard activated else { return false }
        if Self.attribute(kAXMinimizedAttribute, of: window) as? Bool == true {
            guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
            else { return false }
        }
        return AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
