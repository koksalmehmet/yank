// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices
import Foundation

struct ContextPackPart: Equatable, Sendable {
    let heading: String
    let source: String
    let body: String
}

@MainActor
enum ContextPackReader {
    private static let messagingTimeout: Float = 0.15

    /// The parts as one Markdown block. Secrets are always removed before it leaves this function.
    static func markdown(_ parts: [ContextPackPart]) -> String {
        let text = parts.map { part in
            "## \(part.heading)\nSource: \(part.source)\n\n\(part.body)"
        }.joined(separator: "\n\n")
        return LauncherRedactor.redact(text).text
    }

    static func selection(source: String, text: String) -> ContextPackPart {
        ContextPackPart(heading: "Selection", source: source, body: text)
    }

    static func frontmost(app: NSRunningApplication?) -> ContextPackPart {
        let name = app?.localizedName ?? "Unknown app"
        let window = app.flatMap(windowTitle(of:)) ?? ""
        let body = window.isEmpty ? name : "\(name)\n\(window)"
        return ContextPackPart(heading: "Frontmost", source: name, body: body)
    }

    private static func windowTitle(of app: NSRunningApplication) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(application, messagingTimeout) == .success,
              let window = AccessibilityAttributes.elementAttribute(application, kAXFocusedWindowAttribute as CFString)
        else { return nil }
        guard AXUIElementSetMessagingTimeout(window, messagingTimeout) == .success else { return nil }
        return AccessibilityAttributes.stringAttribute(window, kAXTitleAttribute as CFString)
    }
}
