// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
// The Accessibility C types are not annotated Sendable; the compiler does not currently require this.
@preconcurrency import ApplicationServices

/// Typed reads of Accessibility attributes on another app's focused element.
@MainActor
enum AccessibilityAttributes {
    static func elementAttribute(_ element: AXUIElement, _ name: CFString) -> AXUIElement? {
        guard let value = attribute(element, name),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    static func axValueAttribute(
        _ element: AXUIElement,
        _ name: CFString,
        type: AXValueType
    ) -> AXValue? {
        guard let value = attribute(element, name),
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == type else { return nil }
        return axValue
    }

    static func stringAttribute(_ element: AXUIElement, _ name: CFString) -> String? {
        attribute(element, name) as? String
    }

    static func urlAttribute(_ element: AXUIElement, _ name: CFString) -> URL? {
        attribute(element, name) as? URL
    }

    static func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] ?? []
    }

    static func domClasses(of element: AXUIElement) -> [String] {
        attribute(element, "AXDOMClassList" as CFString) as? [String] ?? []
    }

    private static func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name, &value)
        guard result == .success else { return nil }
        return value
    }
}
