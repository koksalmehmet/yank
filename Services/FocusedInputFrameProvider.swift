// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
// The Accessibility C types are not annotated Sendable; the compiler does not currently require this.
@preconcurrency import ApplicationServices

@MainActor
enum FocusedInputFrameProvider {
    static func caretFrame(preferredApp: NSRunningApplication?) -> NSRect? {
        guard AXIsProcessTrusted(),
              let app = usableApp(preferredApp ?? NSWorkspace.shared.frontmostApplication) else {
            return nil
        }

        guard let appElement = CaretLauncherTarget.application(pid: app.processIdentifier),
              let focusedElement = elementAttribute(appElement, kAXFocusedUIElementAttribute as CFString),
              CaretLauncherTarget.setMessagingTimeout(for: focusedElement) else {
            return nil
        }

        if let caretFrame = selectedTextBounds(in: focusedElement) ?? textElementFrame(focusedElement) {
            return appKitRect(fromTopLeftScreenRect: caretFrame)
        }

        return nil
    }

    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField"
    ]
    private static let singleLineHeight: CGFloat = 60
    private static let lineHeight: CGFloat = 20

    private static func textElementFrame(_ element: AXUIElement) -> NSRect? {
        guard let role = stringAttribute(element, kAXRoleAttribute as CFString), textRoles.contains(role),
              let positionValue = axValueAttribute(element, kAXPositionAttribute as CFString, type: .cgPoint),
              let sizeValue = axValueAttribute(element, kAXSizeAttribute as CFString, type: .cgSize) else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        let frame = CGRect(origin: position, size: size)
        guard isUsable(frame) else { return nil }
        if size.height <= singleLineHeight { return frame }
        return CGRect(x: position.x, y: position.y, width: size.width, height: lineHeight)
    }

    nonisolated static func pointerFrame(at location: NSPoint, screenFrames: [NSRect]) -> NSRect? {
        guard screenFrames.contains(where: { $0.contains(location) }) else { return nil }
        return NSRect(x: location.x, y: location.y, width: 1, height: 20)
    }

    private static func usableApp(_ app: NSRunningApplication?) -> NSRunningApplication? {
        guard let app,
              app.processIdentifier > 0,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return nil
        }
        return app
    }

    private static func selectedTextBounds(in element: AXUIElement) -> NSRect? {
        guard let rangeValue = axValueAttribute(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            type: .cfRange
        ) else {
            return nil
        }

        var range = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &range) else { return nil }
        if let bounds = textBounds(rangeValue, in: element), !isCollapsedAtOrigin(bounds) {
            return bounds
        }
        guard range.length == 0, range.location > 0 else { return nil }
        var previous = CFRange(location: range.location - 1, length: 1)
        guard let previousValue = AXValueCreate(.cfRange, &previous),
              let character = textBounds(previousValue, in: element), !isCollapsedAtOrigin(character) else {
            return nil
        }
        return CGRect(x: character.maxX, y: character.minY, width: 0, height: character.height)
    }

    private static func isCollapsedAtOrigin(_ rect: CGRect) -> Bool {
        rect.origin == .zero || (rect.width == 0 && rect.height == 0)
    }

    static func textBounds(_ rangeValue: AXValue, in element: AXUIElement) -> NSRect? {
        var boundsValue: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &boundsValue
        )
        guard result == .success,
              let rawBoundsValue = boundsValue,
              CFGetTypeID(rawBoundsValue) == AXValueGetTypeID() else {
            return nil
        }
        let rectValue = rawBoundsValue as! AXValue
        guard AXValueGetType(rectValue) == .cgRect else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(rectValue, .cgRect, &rect), isUsable(rect) else { return nil }
        return rect
    }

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

    static func domClasses(of element: AXUIElement) -> [String] {
        attribute(element, "AXDOMClassList" as CFString) as? [String] ?? []
    }

    private static func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name, &value)
        guard result == .success else { return nil }
        return value
    }

    private static func appKitRect(fromTopLeftScreenRect rect: NSRect) -> NSRect {
        appKitRect(fromTopLeftScreenRect: rect, mainScreenFrame: NSScreen.screens.first?.frame)
    }

    nonisolated static func appKitRect(fromTopLeftScreenRect rect: NSRect, mainScreenFrame: NSRect?) -> NSRect {
        guard let mainMaxY = mainScreenFrame?.maxY else { return rect }
        return NSRect(
            x: rect.origin.x,
            y: mainMaxY - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    private static func isUsable(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.width.isFinite
            && rect.height.isFinite
            && rect.width >= 0
            && rect.height >= 0
    }
}
