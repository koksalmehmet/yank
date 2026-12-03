// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import ApplicationServices
import Foundation

struct ClipSourceRequest: Sendable {
    let pid: pid_t?
    let deadline: ContinuousClock.Instant
    let revision: Int
}

enum ClipSourceReader {
    static let timeLimit: Duration = .milliseconds(150)

    static func read(pid: pid_t, deadline: ContinuousClock.Instant) -> ClipSource? {
        guard !Task.isCancelled, ContinuousClock.now < deadline, AXIsProcessTrusted() else { return nil }
        let application = AXUIElementCreateApplication(pid)
        for windowAttribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let raw = attribute(windowAttribute, of: application, deadline: deadline),
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { continue }
            let window = raw as! AXUIElement
            if let value = attribute(kAXDocumentAttribute, of: window, deadline: deadline),
               let address = (value as? String) ?? (value as? URL)?.absoluteString,
               let source = ClipSource(documentAddress: address) {
                return source
            }
        }
        return nil
    }

    private static func attribute(
        _ name: String, of element: AXUIElement, deadline: ContinuousClock.Instant
    ) -> CFTypeRef? {
        let remaining = (deadline - ContinuousClock.now).components
        let seconds = Float(remaining.seconds) + Float(remaining.attoseconds) / 1e18
        guard !Task.isCancelled, seconds > 0,
              AXUIElementSetMessagingTimeout(element, seconds) == .success else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        return value
    }
}
