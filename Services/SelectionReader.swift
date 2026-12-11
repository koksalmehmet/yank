// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import ApplicationServices

/// The text selected in the front app, read through Accessibility. Password fields and excluded apps give nothing.
enum SelectionReader {
    struct Read {
        let bundleID: String
        let field: AXUIElement
        let text: String
    }

    @MainActor
    static func read(in app: NSRunningApplication?, excluding excluded: Set<String>) -> Read? {
        guard let app, !app.isTerminated, let bundleID = app.bundleIdentifier,
              app.processIdentifier != NSRunningApplication.current.processIdentifier,
              !excluded.contains(bundleID), AXIsProcessTrusted(),
              let target = CaretLauncherTarget.application(pid: app.processIdentifier),
              let field = AccessibilityAttributes.elementAttribute(target, kAXFocusedUIElementAttribute as CFString),
              CaretLauncherTarget.setMessagingTimeout(for: field)
        else { return nil }
        var subrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard status == .attributeUnsupported || status == .noValue ||
                (status == .success && (subrole as? String) != kAXSecureTextFieldSubrole),
              let text = AccessibilityAttributes.stringAttribute(field, kAXSelectedTextAttribute as CFString),
              !text.allSatisfy(\.isWhitespace) else { return nil }
        return Read(bundleID: bundleID, field: field, text: text)
    }
}
