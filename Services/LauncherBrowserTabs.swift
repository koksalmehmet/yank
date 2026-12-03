// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import ApplicationServices
import CoreServices

actor LauncherBrowserTabs {
    private typealias Events = LauncherAppleEvents
    private enum Target {
        case scripted(app: NSRunningApplication, terms: BrowserTabTerms, window: Events.Descriptor,
                      tab: Events.Descriptor, identifier: String?, title: String?, address: String?)
        case accessible(app: NSRunningApplication, window: AXUIElement, tab: AXUIElement)
    }

    private var targets: [String: Target] = [:]
    private static let accessibilityTimeout: Float = 0.1

    func frontAddress(bundleID: String, ask: Bool) -> String? {
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == bundleID && !$0.isTerminated
        }), let browser = LauncherBrowser(rawValue: bundleID) else { return nil }
        if browser == .firefox || browser == .zen {
            Log.app.info("This browser does not expose the page address.")
            return nil
        }
        do {
            guard let terms = try BrowserTabTerms(app: app, browser: browser),
                  let events = Events(application: app, target: .browser(browser)) else { return nil }
            try events.authorize(ask: ask)
            guard let window = try frontWindow(events, terms: terms) else { return nil }
            let tab: Events.Descriptor?
            switch terms.selection {
            case let .tab(property):
                tab = try events.get(property, of: window)
            case let .index(property):
                let position = try events.get(property, of: window)?.int32Value ?? 1
                let tabs = try tabList(events, terms: terms, window: window)
                let index = Int(position) - 1
                tab = tabs.indices.contains(index) ? tabs[index] : tabs.first
            case .command:
                tab = try tabList(events, terms: terms, window: window).first
            }
            guard let tab else { return nil }
            let address = try events.get(terms.tabURL, of: tab)?.stringValue
            guard let address, !address.isEmpty, address != "about:blank" else { return nil }
            return address
        } catch {
            if (error as? Events.Failure)?.denied == true {
                Log.app.info("Browser automation was not allowed, so the page address was left out.")
            } else {
                noteFailure(error)
            }
            return nil
        }
    }

    private func frontWindow(_ events: Events, terms: BrowserTabTerms) throws -> Events.Descriptor? {
        let windowIDs = Events.elements(try events.get(terms.windowID, of: try Events.all(terms.windowClass)))
        var chosen: Events.Descriptor?
        var best = Int32.max
        for windowID in windowIDs {
            let window = try Events.identified(terms.windowClass, by: windowID)
            let index = try events.get(terms.windowIndex, of: window)?.int32Value ?? Int32.max
            if index < best {
                best = index
                chosen = window
            }
        }
        return chosen
    }

    private func tabList(
        _ events: Events, terms: BrowserTabTerms, window: Events.Descriptor
    ) throws -> [Events.Descriptor] {
        let allTabs = try Events.all(terms.tabClass, in: window)
        return Events.elements(try events.send(AEEventID(kAEGetData), to: allTabs))
    }

    func scan(ask: Bool) -> [LauncherIntegration.Result] {
        var results: [LauncherIntegration.Result] = []
        var nextTargets: [String: Target] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard !Task.isCancelled else { return [] }
            guard let id = app.bundleIdentifier, let browser = LauncherBrowser(rawValue: id),
                  !app.isTerminated else { continue }
            if browser == .firefox || browser == .zen {
                scanAccessibility(app, results: &results, targets: &nextTargets)
            } else {
                do {
                    guard let terms = try BrowserTabTerms(app: app, browser: browser) else { continue }
                    try scanScripting(app, browser: browser, terms: terms, ask: ask, results: &results, targets: &nextTargets)
                } catch is CancellationError {
                    return []
                } catch {
                    noteFailure(error)
                }
            }
        }
        guard !Task.isCancelled else { return [] }
        targets = nextTargets
        return results
    }

    private func scanScripting(
        _ app: NSRunningApplication, browser: LauncherBrowser, terms: BrowserTabTerms, ask: Bool,
        results: inout [LauncherIntegration.Result],
        targets: inout [String: Target]
    ) throws {
        guard let events = Events(application: app, target: .browser(browser)) else { return }
        try events.authorize(ask: ask)
        let allWindows = try Events.all(terms.windowClass)
        let windowIDs = Events.elements(try events.get(terms.windowID, of: allWindows))
        for windowID in windowIDs {
            let window = try Events.identified(terms.windowClass, by: windowID)
            let allTabs = try Events.all(terms.tabClass, in: window)
            let tabs: [Events.Descriptor]
            do {
                tabs = Events.elements(try events.send(AEEventID(kAEGetData), to: allTabs))
            } catch let error as Events.Failure where error.status == errAENoSuchObject {
                continue
            }
            for tab in tabs {
                guard tab.descriptorType == typeObjectSpecifier else { continue }
                do {
                    let title = try events.get(terms.tabTitle, of: tab)?.stringValue
                    let address = try events.get(terms.tabURL, of: tab)?.stringValue
                    guard let address, !address.isEmpty, address != "about:blank" else { continue }
                    let identifier = try terms.tabID.flatMap { try events.get($0, of: tab)?.stringValue }
                    let label = title.flatMap { $0.isEmpty ? nil : $0 } ?? address
                    let target = Target.scripted(app: app, terms: terms, window: window, tab: tab,
                                                 identifier: identifier, title: title, address: address)
                    add(label, address: address, app: app, target: target, results: &results, targets: &targets)
                } catch let error as Events.Failure where error.status == errAENoSuchObject {
                    continue
                }
            }
        }
    }

    private func scanAccessibility(
        _ app: NSRunningApplication, results: inout [LauncherIntegration.Result], targets: inout [String: Target]
    ) {
        guard AXIsProcessTrusted() else { return }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard let windows = Self.attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] else { return }
        for window in windows {
            var elements = [window]
            while let element = elements.popLast() {
                guard !Task.isCancelled else { return }
                guard let role = Self.attribute(kAXRoleAttribute, of: element) as? String, role != "AXWebArea" else {
                    continue
                }
                if role == kAXTabGroupRole {
                    let tabs = Self.attribute(kAXTabsAttribute, of: element) as? [AXUIElement]
                        ?? Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
                    for tab in tabs {
                        guard !Task.isCancelled else { return }
                        guard Self.attribute(kAXRoleAttribute, of: tab) as? String == kAXRadioButtonRole,
                              let title = Self.accessibilityTitle(of: tab) else { continue }
                        add(title, address: nil, app: app, target: .accessible(app: app, window: window, tab: tab),
                            results: &results, targets: &targets)
                    }
                } else if let children = Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] {
                    elements.append(contentsOf: children)
                }
            }
        }
    }

    private func add(
        _ title: String, address: String?, app: NSRunningApplication, target: Target,
        results: inout [LauncherIntegration.Result], targets: inout [String: Target]
    ) {
        let id = UUID().uuidString
        targets[id] = target
        let browser = app.localizedName ?? app.bundleIdentifier ?? "Browser"
        results.append(LauncherIntegration.tabs.result(
            id: id, title: title, subtitle: [browser, address].compactMap { $0 }.joined(separator: " · "),
            keywords: [browser, address].compactMap { $0 }, symbol: "macwindow", action: .open
        ) { await self.switchTo(id) })
    }

    private func switchTo(_ id: String) async -> Bool {
        guard await SettingsManager.shared.isToolEnabled(.tabs), let target = targets[id] else { return false }
        switch target {
        case let .scripted(app, terms, window, tab, identifier, title, address):
            guard !app.isTerminated, let browser = app.bundleIdentifier.flatMap(LauncherBrowser.init(rawValue:)),
                  let events = Events(application: app, target: .browser(browser)) else { return false }
            do {
                if let tabID = terms.tabID, let identifier {
                    guard try events.get(tabID, of: tab)?.stringValue == identifier else { return false }
                } else {
                    guard try events.get(terms.tabTitle, of: tab)?.stringValue == title,
                          try events.get(terms.tabURL, of: tab)?.stringValue == address else { return false }
                }
                switch terms.selection {
                case let .index(property):
                    guard let tabID = terms.tabID, let identifier else { return false }
                    let allTabs = try Events.all(terms.tabClass, in: window)
                    let ids = Events.elements(try events.get(tabID, of: allTabs))
                    guard let index = ids.firstIndex(where: { $0.stringValue == identifier }),
                          let position = Int32(exactly: index + 1) else { return false }
                    try events.set(property, of: window, to: .init(int32: position))
                case let .tab(property):
                    try events.set(property, of: window, to: tab)
                case let .command(suite, event):
                    try events.send(event, to: tab, eventClass: suite)
                }
                if let minimized = terms.minimized,
                   try events.get(minimized, of: window)?.booleanValue == true {
                    try events.set(minimized, of: window, to: .init(boolean: false))
                }
                try events.set(terms.windowIndex, of: window, to: .init(int32: 1))
                return await Self.activate(app)
            } catch {
                noteFailure(error)
                return false
            }
        case let .accessible(app, window, tab):
            guard AXIsProcessTrusted(), !app.isTerminated,
                  Self.attribute(kAXRoleAttribute, of: tab) as? String == kAXRadioButtonRole,
                  await Self.activate(app) else { return false }
            if Self.attribute(kAXMinimizedAttribute, of: window) as? Bool == true {
                guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
                else { return false }
            }
            guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else { return false }
            return AXUIElementPerformAction(tab, kAXPressAction as CFString) == .success
        }
    }

    private func noteFailure(_ error: Error) {
        guard (error as? Events.Failure)?.denied != true else { return }
        Log.app.warning("Could not access a browser’s launcher tabs.")
    }

    @MainActor private static func activate(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        if app.isActive { return true }
        let yank = NSApplication.shared
        if yank.isActive { yank.yieldActivation(to: app) }
        return app.activate()
    }

    private static func accessibilityTitle(of tab: AXUIElement) -> String? {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let title = attribute(name, of: tab) as? String, !title.isEmpty { return title }
        }
        return nil
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementSetMessagingTimeout(element, accessibilityTimeout) == .success,
              AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}

private struct BrowserTabTerms {
    private typealias Events = LauncherAppleEvents
    enum Selection {
        case index(DescType)
        case tab(DescType)
        case command(AEEventClass, AEEventID)
    }

    let windowClass: DescType
    let windowID: DescType
    let windowIndex: DescType
    let tabClass: DescType
    let tabTitle: DescType
    let tabURL: DescType
    let tabID: DescType?
    let minimized: DescType?
    let selection: Selection

    init?(app: NSRunningApplication, browser: LauncherBrowser) throws {
        guard let url = app.bundleURL, let bundle = Bundle(url: url),
              let filename = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let definition = bundle.url(forResource: filename, withExtension: nil) else { return nil }
        let dictionary = try XMLDocument(contentsOf: definition, options: .nodeLoadExternalEntitiesNever)
        guard let tab = try dictionary.nodes(forXPath: "//class[@name='tab']").first as? XMLElement,
              let tabClass = Self.code(tab),
              let tabTitle = Self.property("title", in: [tab]) ?? Self.property("name", in: [tab]),
              let tabURL = Self.property("URL", in: [tab]) else { return nil }
        let windowTerms = try dictionary.nodes(forXPath: "//class[@name='window'] | //class-extension[@extends='window']")
            .compactMap { $0 as? XMLElement }
        guard windowTerms.contains(where: { term in
            term.elements(forName: "element").contains { $0.attribute(forName: "type")?.stringValue == "tab" }
        }) else { return nil }
        let baseWindow = windowTerms.first { $0.name == "class" }
        let safari = browser == .safari
        guard let windowClass = Self.code(baseWindow) ?? (safari ? DescType(cWindow) : nil),
              let windowID = Self.property("id", in: windowTerms) ?? (safari ? DescType(pID) : nil),
              let windowIndex = Self.property("index", in: windowTerms, writable: true) ?? (safari ? DescType(pIndex) : nil)
        else { return nil }
        self.windowClass = windowClass
        self.windowID = windowID
        self.windowIndex = windowIndex
        self.tabClass = tabClass
        self.tabTitle = tabTitle
        self.tabURL = tabURL
        tabID = Self.property("id", in: [tab])
        minimized = Self.property("minimized", in: windowTerms, writable: true)
            ?? Self.property("miniaturized", in: windowTerms, writable: true)
            ?? (safari ? Events.code("pmnd") : nil)
        if tabID != nil, let index = Self.property("active tab index", in: windowTerms, writable: true) {
            selection = .index(index)
        } else if let current = Self.property("current tab", in: windowTerms, writable: true)
                    ?? Self.property("active tab", in: windowTerms, writable: true) {
            selection = .tab(current)
        } else if tab.elements(forName: "responds-to").contains(where: {
            $0.attribute(forName: "command")?.stringValue == "select"
        }), let code = try dictionary.nodes(forXPath: "//command[@name='select'][direct-parameter]/@code").first?.stringValue,
            code.utf8.count == 8,
            let suite = Events.code(String(code.prefix(4))), let event = Events.code(String(code.suffix(4))) {
            selection = .command(suite, event)
        } else {
            return nil
        }
    }

    private static func code(_ element: XMLElement?) -> DescType? {
        element?.attribute(forName: "code")?.stringValue.flatMap(Events.code)
    }

    private static func property(_ name: String, in terms: [XMLElement], writable: Bool = false) -> DescType? {
        let property = terms.lazy.flatMap { $0.elements(forName: "property") }.first {
            $0.attribute(forName: "name")?.stringValue == name
        }
        if writable, property?.attribute(forName: "access")?.stringValue == "r" { return nil }
        return code(property)
    }
}
