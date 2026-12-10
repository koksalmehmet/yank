// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
@preconcurrency import ApplicationServices

/// The Save command: keeps what the person is looking at in the front app. A selection wins over a page, and a page
/// wins over the files selected in Finder.
@MainActor
final class SaveCommand {
    private enum Source {
        case selection(String)
        case page(String)
        case files([URL])
    }

    private static let maxNodes = 400
    private static let pointerParentLimit = 6
    private static let keyOrigin = "save"
    private static let webAddressPrefixes = ["https://", "http://"]

    private let library: SavedLibrary
    private let finder = FinderSelection()
    private let hud = YankActionHUD()
    private var task: Task<Void, Never>?

    init(library: SavedLibrary) {
        self.library = library
    }

    func run() {
        let app = NSWorkspace.shared.frontmostApplication
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            await save(from: app)
        }
    }

    private func save(from app: NSRunningApplication?) async {
        do {
            guard let source = try await find(in: app) else {
                say("Nothing to save")
                return
            }
            switch source {
            case let .selection(text): report([try await library.saveText(text)])
            case let .page(address): report([try await library.savePage(address)])
            case let .files(urls):
                var outcomes: [SavedLibrary.Result] = []
                for url in urls {
                    if let outcome = try await library.takeFile(url, kept: true, origin: Self.keyOrigin) {
                        outcomes.append(outcome)
                    }
                }
                guard !outcomes.isEmpty else {
                    say("That file is too large to save")
                    return
                }
                report(outcomes)
            }
        } catch let failure as LauncherAppleEvents.Failure where failure.denied {
            say("Allow Yank to control Finder in System Settings")
        } catch is CancellationError {
            return
        } catch {
            Log.store.error("Could not save to the library.")
            say("Could not save")
        }
    }

    private func find(in app: NSRunningApplication?) async throws -> Source? {
        if let read = SelectionReader.read(in: app, excluding: SettingsManager.shared.excludedBundleIDs) {
            return .selection(read.text)
        }
        guard let app else { return nil }
        if let address = pageAddress(in: app) { return .page(address) }
        if app.bundleIdentifier == "com.apple.finder" {
            if let file = fileUnderPointer(in: app) { return .files([file]) }
            let urls = try await finder.files()
            if !urls.isEmpty { return .files(urls) }
        }
        return nil
    }

    private func fileUnderPointer(in app: NSRunningApplication) -> URL? {
        guard AXIsProcessTrusted(), let pointer = CGEvent(source: nil)?.location else { return nil }
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(pointer.x), Float(pointer.y), &hit)
        guard status == .success else { return nil }
        for _ in 0..<Self.pointerParentLimit {
            guard let element = hit else { return nil }
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == app.processIdentifier else { return nil }
            let url = AccessibilityAttributes.urlAttribute(element, kAXURLAttribute as CFString) ??
                AccessibilityAttributes.stringAttribute(element, kAXURLAttribute as CFString).flatMap(URL.init(string:))
            if let url, url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == true { return url }
            hit = AccessibilityAttributes.elementAttribute(element, kAXParentAttribute as CFString)
        }
        return nil
    }

    /// The address of the page the front browser window shows, if the browser tells Accessibility.
    private func pageAddress(in app: NSRunningApplication) -> String? {
        guard let id = app.bundleIdentifier, LauncherBrowser(rawValue: id) != nil, AXIsProcessTrusted(),
              let application = CaretLauncherTarget.application(pid: app.processIdentifier),
              let window = AccessibilityAttributes.elementAttribute(application, kAXFocusedWindowAttribute as CFString)
        else { return nil }
        if let document = AccessibilityAttributes.stringAttribute(window, kAXDocumentAttribute as CFString),
           Self.isWebAddress(document) {
            return document
        }
        var queue = AccessibilityAttributes.children(of: window)
        var visited = 0
        while !queue.isEmpty, visited < Self.maxNodes {
            let element = queue.removeFirst()
            visited += 1
            if let address = AccessibilityAttributes.urlAttribute(element, kAXURLAttribute as CFString)?.absoluteString,
               Self.isWebAddress(address) {
                return address
            }
            queue += AccessibilityAttributes.children(of: element)
        }
        return nil
    }

    private static func isWebAddress(_ text: String) -> Bool {
        webAddressPrefixes.contains { text.lowercased().hasPrefix($0) }
    }

    private func report(_ outcomes: [SavedLibrary.Result]) {
        let label = outcomes.count > 1 ? "\(outcomes.count) files" : "“\(outcomes[0].record.name)”"
        let added = outcomes.filter(\.isNew).map(\.record.id)
        guard !added.isEmpty else {
            say("Already saved \(label)")
            return
        }
        hud.show(.init(message: "Saved \(label)", undo: { [library] in
            do {
                for id in added { _ = try library.store.delete(id: id) }
                return true
            } catch {
                return false
            }
        }), on: nil)
    }

    private func say(_ message: String) {
        hud.show(.init(message: message), on: nil)
    }
}
