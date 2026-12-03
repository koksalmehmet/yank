// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices
import Foundation

actor LauncherMenuReader {
    private static let replyTimeout: Float = 0.1
    private static let scanDuration: Duration = .milliseconds(750)
    private static let maximumDepth = 8
    private static let maximumVisited = 1200
    private static let appleMenuGlyph = "\u{F8FF}"

    private let pid: pid_t
    private let launchDate: Date?
    private var targets: [String: [Node]] = [:]

    init(pid: pid_t, launchDate: Date?) {
        self.pid = pid
        self.launchDate = launchDate
    }

    func read() -> [LauncherMenuSearch.Item] {
        guard !Task.isCancelled, AXIsProcessTrusted() else { return [] }
        var scan = Scan()
        do {
            guard let bar = try menuBar(using: scan.budget) else { return [] }
            scan.visited.insert(bar)
            try descend(bar, ancestors: [], path: [], into: &scan)
        } catch ReadError.stopped {
        } catch {
            return []
        }
        guard !Task.isCancelled else { return [] }
        targets = scan.targets
        return scan.items
    }

    func press(_ name: String) async -> Bool {
        guard let path = targets[name], AXIsProcessTrusted() else { return false }
        let activated = await MainActor.run {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated, app.launchDate == launchDate else { return false }
            if app.isActive { return true }
            let yank = NSApplication.shared
            if yank.isActive { yank.yieldActivation(to: app) }
            return app.activate()
        }
        guard activated else { return false }

        let budget = Budget()
        do {
            guard var parent = try menuBar(using: budget) else { return false }
            for node in path {
                guard let child = try children(of: parent, at: node.index, limit: 1, using: budget).first,
                      CFEqual(child, node.element),
                      let currentParent = try element(kAXParentAttribute, of: child, using: budget),
                      CFEqual(currentParent, parent),
                      try string(kAXRoleAttribute, of: child, using: budget) == node.role,
                      try string(kAXTitleAttribute, of: child, using: budget) == node.title,
                      try available(child, requireEnabled: node.role == kAXMenuItemRole as String, using: budget)
                else { return false }
                parent = child
            }
            return try budget.request(on: parent) {
                AXUIElementPerformAction(parent, kAXPressAction as CFString)
            } == .success
        } catch {
            return false
        }
    }

    private struct Node {
        let element: AXUIElement
        let index: Int
        let role: String
        let title: String?
    }

    private struct Scan {
        let budget = Budget()
        var remaining = LauncherMenuReader.maximumVisited
        var visited: Set<AXUIElement> = []
        var occurrences: [[String]: Int] = [:]
        var items: [LauncherMenuSearch.Item] = []
        var targets: [String: [Node]] = [:]

        var hasRoom: Bool { remaining > 0 && items.count < LauncherMenuSearch.maximumItems }
    }

    private func descend(
        _ parent: AXUIElement, ancestors: [Node], path: [String], into scan: inout Scan
    ) throws {
        guard scan.hasRoom, ancestors.count < Self.maximumDepth else { return }
        let children = try children(of: parent, limit: scan.remaining, using: scan.budget)
        for (index, child) in children.enumerated() {
            guard scan.hasRoom else { return }
            scan.remaining -= 1
            guard scan.visited.insert(child).inserted else { continue }
            do {
                guard let role = try string(kAXRoleAttribute, of: child, using: scan.budget) else { continue }
                let isCommand = role == kAXMenuItemRole as String
                let isMenu = role == kAXMenuRole as String
                guard isCommand || isMenu || role == kAXMenuBarItemRole as String else { continue }
                let title = try string(kAXTitleAttribute, of: child, using: scan.budget)
                let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if ancestors.isEmpty, index == 0, Self.isAppleMenu(trimmed) { continue }

                let identity = path + [trimmed]
                let occurrence = scan.occurrences[identity, default: 0]
                if isCommand { scan.occurrences[identity] = occurrence + 1 }
                guard try available(child, requireEnabled: isCommand, using: scan.budget) else { continue }

                let nodes = ancestors + [Node(element: child, index: index, role: role, title: title)]
                if isCommand, !trimmed.isEmpty {
                    let name = LauncherMenuSearch.name(path: path, title: trimmed, occurrence: occurrence)
                    let shortcut = try shortcut(of: child, using: scan.budget)
                    scan.items.append(.init(
                        name: name, title: trimmed, path: LauncherMenuSearch.path(path),
                        shortcut: shortcut, enabled: true
                    ))
                    scan.targets[name] = nodes
                }

                let childPath = trimmed.isEmpty || (isMenu && !ancestors.isEmpty) ? path : identity
                try descend(child, ancestors: nodes, path: childPath, into: &scan)
            } catch ReadError.invalid {
                continue
            }
        }
    }

    private func menuBar(using budget: Budget) throws -> AXUIElement? {
        try element(kAXMenuBarAttribute, of: AXUIElementCreateApplication(pid), using: budget)
    }

    private func shortcut(of element: AXUIElement, using budget: Budget) throws -> String? {
        let character = try string(kAXMenuItemCmdCharAttribute, of: element, using: budget)
        let glyph = try integer(kAXMenuItemCmdGlyphAttribute, of: element, using: budget)
        let virtualKey = try integer(kAXMenuItemCmdVirtualKeyAttribute, of: element, using: budget)
        let modifiers = try integer(kAXMenuItemCmdModifiersAttribute, of: element, using: budget) ?? 0
        return LauncherMenuShortcut(
            character: character, glyph: glyph, virtualKey: virtualKey,
            modifiers: UInt32(bitPattern: Int32(truncatingIfNeeded: modifiers))
        ).label
    }

    private func available(_ element: AXUIElement, requireEnabled: Bool, using budget: Budget) throws -> Bool {
        if let hidden = try copy(kAXHiddenAttribute, of: element, using: budget) {
            guard let hidden = hidden as? Bool, !hidden else { return false }
        }
        guard let enabled = try copy(kAXEnabledAttribute, of: element, using: budget) else {
            return !requireEnabled
        }
        return enabled as? Bool == true
    }

    private func children(
        of element: AXUIElement, at index: Int = 0, limit: Int, using budget: Budget
    ) throws -> [AXUIElement] {
        var values: CFArray?
        let error = try budget.request(on: element) {
            AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, index, limit, &values)
        }
        switch error {
        case .success: return values as? [AXUIElement] ?? []
        case .noValue, .attributeUnsupported: return []
        default: throw ReadError.invalid
        }
    }

    private func element(_ name: String, of parent: AXUIElement, using budget: Budget) throws -> AXUIElement? {
        guard let value = try copy(name, of: parent, using: budget),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func string(_ name: String, of element: AXUIElement, using budget: Budget) throws -> String? {
        try copy(name, of: element, using: budget) as? String
    }

    private func integer(_ name: String, of element: AXUIElement, using budget: Budget) throws -> Int? {
        try copy(name, of: element, using: budget) as? Int
    }

    private func copy(_ name: String, of element: AXUIElement, using budget: Budget) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let error = try budget.request(on: element) {
            AXUIElementCopyAttributeValue(element, name as CFString, &value)
        }
        switch error {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw ReadError.invalid
        }
    }

    private enum ReadError: Error {
        case stopped
        case invalid
    }

    private struct Budget {
        let deadline = ContinuousClock.now + LauncherMenuReader.scanDuration

        func request(on element: AXUIElement, _ work: () -> AXError) throws -> AXError {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard !Task.isCancelled, remaining > .zero else { throw ReadError.stopped }
            let timeout = min(LauncherMenuReader.replyTimeout, Float(remaining / .seconds(1)))
            guard AXUIElementSetMessagingTimeout(element, timeout) == .success else {
                throw ReadError.invalid
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { throw ReadError.stopped }
            return work()
        }
    }

    private static func isAppleMenu(_ title: String) -> Bool {
        title.isEmpty || title == appleMenuGlyph || title == "Apple"
    }
}
