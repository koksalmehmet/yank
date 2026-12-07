// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices

@MainActor
enum LauncherWindows {
    static let provider = "windows"
    private static let permissionCommand = "accessibility"

    /// Where a window was before a layout moved it, so Restore window can put it back.
    private struct Remembered {
        let window: AXUIElement
        let original: CGRect
        var placed: CGRect
    }

    private static var remembered: [Remembered] = []
    private static let rememberedLimit = 16
    /// How far a window may sit from where a layout put it and still count as untouched.
    private static let placementTolerance: CGFloat = 2

    static var items: [LauncherItem] {
        let commands = LauncherWindowPlacement.allCases
        guard AXIsProcessTrusted() else {
            return [item(
                name: permissionCommand, title: "Window commands need Accessibility",
                symbol: "accessibility", action: .open, keywords: commands.map { title(for: $0) }
            )]
        }
        return commands.map { command in
            item(name: command.rawValue, title: title(for: command),
                 symbol: command == .nextDisplay ? "display" : "macwindow", action: .run, keywords: ["window"])
        }
    }

    static func run(_ name: String, action: LauncherAction, for app: NSRunningApplication?) -> Bool {
        if name == permissionCommand, action == .open {
            return AccessibilityPermission.openSettings()
        }
        guard action == .run, let command = LauncherWindowPlacement(rawValue: name),
              AXIsProcessTrusted(), let app, !app.isTerminated,
              app.processIdentifier > 0, app.processIdentifier != NSRunningApplication.current.processIdentifier,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return false }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = windowAttribute(kAXFocusedWindowAttribute, of: appElement)
                ?? windowAttribute(kAXMainWindowAttribute, of: appElement),
              let position = position(of: window), let size = size(of: window) else { return false }
        let current = CGRect(origin: position, size: size)

        let screens = NSScreen.screens
        // AX uses the top of the primary display even when keyboard focus is on another display.
        guard let primaryTop = screens.first?.frame.maxY else { return false }
        let screenFrames = screens.map {
            LauncherWindowPlacement.accessibilityFrame($0.frame, primaryScreenTop: primaryTop)
        }
        guard let index = LauncherWindowPlacement.screenIndex(for: current, in: screenFrames) else { return false }
        let visible = LauncherWindowPlacement.accessibilityFrame(screens[index].visibleFrame, primaryScreenTop: primaryTop)
        var next: CGRect?
        if command == .nextDisplay, screens.count > 1 {
            let nextScreen = screens[(index + 1) % screens.count]
            next = LauncherWindowPlacement.accessibilityFrame(nextScreen.visibleFrame, primaryScreenTop: primaryTop)
        }
        guard let target = command.targetFrame(in: visible, nextScreen: next, window: current) else { return false }
        remember(window, current: current)

        var origin = target.origin
        var requestedSize = target.size
        // macOS limits a resize to what fits on screen from where the window is, so move it first.
        if let value = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
        if size != requestedSize, let value = AXValueCreate(.cgSize, &requestedSize) {
            // Apps can refuse the write or accept a constrained size. Place the size they report.
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
            let actual = Self.size(of: window) ?? size
            if let adjusted = command.targetFrame(in: visible, nextScreen: next, window: current, usingSize: actual) {
                origin = adjusted.origin
            }
        }
        guard let value = AXValueCreate(.cgPoint, &origin),
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success else {
            return false
        }
        recordPlaced(window)
        return true
    }

    /// Puts the front window back where it was before its first layout, one layout press or many.
    static func restore(for app: NSRunningApplication?) -> Bool {
        guard AXIsProcessTrusted(), let app, !app.isTerminated,
              app.processIdentifier > 0, app.processIdentifier != NSRunningApplication.current.processIdentifier else {
            return false
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = windowAttribute(kAXFocusedWindowAttribute, of: appElement)
                ?? windowAttribute(kAXMainWindowAttribute, of: appElement),
              let index = remembered.firstIndex(where: { CFEqual($0.window, window) }) else { return false }
        let original = remembered.remove(at: index).original
        do {
            try setPosition(original.origin, of: window)
            try setSize(original.size, of: window)
            try setPosition(original.origin, of: window)
        } catch {
            Log.app.warning("Could not restore a window to where it was.")
            return false
        }
        return true
    }

    private static func remember(_ window: AXUIElement, current: CGRect) {
        if let index = remembered.firstIndex(where: { CFEqual($0.window, window) }) {
            let entry = remembered[index]
            if abs(entry.placed.minX - current.minX) <= placementTolerance,
               abs(entry.placed.minY - current.minY) <= placementTolerance,
               abs(entry.placed.width - current.width) <= placementTolerance,
               abs(entry.placed.height - current.height) <= placementTolerance { return }
            remembered.remove(at: index)
        }
        remembered.append(Remembered(window: window, original: current, placed: current))
        if remembered.count > rememberedLimit { remembered.removeFirst() }
    }

    private static func recordPlaced(_ window: AXUIElement) {
        guard let index = remembered.firstIndex(where: { CFEqual($0.window, window) }),
              let position = position(of: window), let size = size(of: window) else { return }
        remembered[index].placed = CGRect(origin: position, size: size)
    }

    struct WindowTarget {
        let pid: pid_t
        let launchDate: Date?
        let element: AXUIElement
        let frame: CGRect
    }

    static func captureFrontWindow() throws -> WindowTarget {
        guard AXIsProcessTrusted() else { throw YankPlanError("Window commands need Accessibility.") }
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
              app.processIdentifier > 0,
              app.processIdentifier != NSRunningApplication.current.processIdentifier,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw YankPlanError("Bring the app forward, then run this again.")
        }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = copiedElement(kAXFocusedWindowAttribute, of: application)
                ?? copiedElement(kAXMainWindowAttribute, of: application) else {
            throw YankPlanError("Could not find the front window.")
        }
        guard let position = position(of: window), let size = size(of: window) else {
            throw YankPlanError("Could not read the front window.")
        }
        return WindowTarget(
            pid: app.processIdentifier, launchDate: app.launchDate,
            element: window, frame: CGRect(origin: position, size: size)
        )
    }

    static func move(_ target: WindowTarget, x: CGFloat, y: CGFloat) throws {
        try verifyTarget(target)
        try setPosition(CGPoint(x: x, y: y), of: target.element)
    }

    static func resize(_ target: WindowTarget, width: CGFloat, height: CGFloat) throws {
        guard width > 0, height > 0 else {
            throw YankPlanError("Width and height must be greater than zero.")
        }
        try verifyTarget(target)
        try setSize(CGSize(width: width, height: height), of: target.element)
    }

    static func snap(_ target: WindowTarget, to placement: LauncherWindowPlacement) throws {
        try verifyTarget(target)
        guard let position = position(of: target.element), let size = size(of: target.element) else {
            throw YankPlanError("Could not read the front window.")
        }
        try place(placement, on: target.element, current: CGRect(origin: position, size: size))
    }

    static func restorePosition(of target: WindowTarget) throws {
        try verifyTarget(target)
        try setPosition(target.frame.origin, of: target.element)
    }

    static func restoreSize(of target: WindowTarget) throws {
        try verifyTarget(target)
        try setSize(target.frame.size, of: target.element)
    }

    static func restoreFrame(of target: WindowTarget) throws {
        try verifyTarget(target)
        try setPosition(target.frame.origin, of: target.element)
        try setSize(target.frame.size, of: target.element)
        try setPosition(target.frame.origin, of: target.element)
    }

    static func placement(matching text: String) -> LauncherWindowPlacement? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LauncherWindowPlacement(rawValue: trimmed) { return exact }
        return LauncherWindowPlacement.allCases.first {
            title(for: $0).compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }

    private static func item(
        name: String, title: String, symbol: String, action: LauncherAction, keywords: [String]
    ) -> LauncherItem {
        LauncherItem(
            command: LauncherCommand(
                id: .init(provider: provider, name: name),
                title: title,
                subtitle: nil,
                keywords: keywords,
                defaultAction: action.commandAction,
                otherActions: []
            ),
            icon: .symbol(symbol)
        )
    }

    private static func title(for command: LauncherWindowPlacement) -> String {
        switch command {
        case .leftHalf: "Left half"
        case .rightHalf: "Right half"
        case .topHalf: "Top half"
        case .bottomHalf: "Bottom half"
        case .topLeft: "Top left"
        case .topRight: "Top right"
        case .bottomLeft: "Bottom left"
        case .bottomRight: "Bottom right"
        case .leftThird: "Left third"
        case .centerThird: "Center third"
        case .rightThird: "Right third"
        case .leftTwoThirds: "Left two thirds"
        case .rightTwoThirds: "Right two thirds"
        case .maximize: "Maximize"
        case .center: "Center"
        case .nextDisplay: "Next display"
        }
    }

    private static func verifyTarget(_ target: WindowTarget) throws {
        guard AXIsProcessTrusted() else { throw YankPlanError("Window commands need Accessibility.") }
        guard let app = NSRunningApplication(processIdentifier: target.pid),
              !app.isTerminated, app.launchDate == target.launchDate else {
            throw YankPlanError("That window is no longer open.")
        }
        let application = AXUIElementCreateApplication(target.pid)
        guard let raw = attribute(kAXWindowsAttribute, of: application) as? [AnyObject],
              raw.contains(where: { CFGetTypeID($0) == AXUIElementGetTypeID() && CFEqual($0, target.element) }) else {
            throw YankPlanError("That window is no longer open.")
        }
    }

    private static func copiedElement(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let raw = attribute(name, of: element), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        // AXUIElement has no failing cast from CFTypeRef; the type id above is the check.
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private static func setPosition(_ point: CGPoint, of window: AXUIElement) throws {
        var origin = point
        guard let value = AXValueCreate(.cgPoint, &origin),
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success else {
            throw YankPlanError("Could not move the window.")
        }
    }

    private static func setSize(_ size: CGSize, of window: AXUIElement) throws {
        var requested = size
        guard let value = AXValueCreate(.cgSize, &requested),
              AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success else {
            throw YankPlanError("Could not resize the window.")
        }
    }

    private static func place(
        _ command: LauncherWindowPlacement, on window: AXUIElement, current: CGRect
    ) throws {
        let screens = NSScreen.screens
        guard let primaryTop = screens.first?.frame.maxY else {
            throw YankPlanError("Could not read the display.")
        }
        let screenFrames = screens.map {
            LauncherWindowPlacement.accessibilityFrame($0.frame, primaryScreenTop: primaryTop)
        }
        guard let index = LauncherWindowPlacement.screenIndex(for: current, in: screenFrames) else {
            throw YankPlanError("Could not find the window’s display.")
        }
        let visible = LauncherWindowPlacement.accessibilityFrame(
            screens[index].visibleFrame, primaryScreenTop: primaryTop
        )
        var next: CGRect?
        if command == .nextDisplay, screens.count > 1 {
            let nextScreen = screens[(index + 1) % screens.count]
            next = LauncherWindowPlacement.accessibilityFrame(nextScreen.visibleFrame, primaryScreenTop: primaryTop)
        }
        guard var target = command.targetFrame(in: visible, nextScreen: next, window: current) else {
            throw YankPlanError("Could not place the window.")
        }
        try setPosition(target.origin, of: window)
        if current.size != target.size {
            try setSize(target.size, of: window)
            let actual = size(of: window) ?? current.size
            if let adjusted = command.targetFrame(
                in: visible, nextScreen: next, window: current, usingSize: actual
            ) {
                target = adjusted
                try setPosition(target.origin, of: window)
            }
        }
    }

    private static func windowAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let raw = attribute(name, of: element), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let window = raw as! AXUIElement
        return window
    }

    private static func position(of window: AXUIElement) -> CGPoint? {
        guard let value = valueAttribute(kAXPositionAttribute, of: window, type: .cgPoint) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point), point.x.isFinite, point.y.isFinite else { return nil }
        return point
    }

    private static func size(of window: AXUIElement) -> CGSize? {
        guard let value = valueAttribute(kAXSizeAttribute, of: window, type: .cgSize) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size),
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    private static func valueAttribute(_ name: String, of element: AXUIElement, type: AXValueType) -> AXValue? {
        guard let raw = attribute(name, of: element), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        return AXValueGetType(value) == type ? value : nil
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
