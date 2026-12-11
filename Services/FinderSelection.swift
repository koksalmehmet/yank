// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import CoreServices

/// The files selected in Finder, asked for through Apple Events. macOS asks the person once to allow it.
actor FinderSelection {
    private typealias Events = LauncherAppleEvents
    private static let bundleID = "com.apple.finder"
    private static let selectionTerm = "sele"
    private static let urlTerm = "furl"

    func files() throws -> [URL] {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first,
              let events = Events(application: finder, target: .init(tool: .launcher, bundleID: Self.bundleID)),
              let selection = Events.code(Self.selectionTerm), let address = Events.code(Self.urlTerm)
        else { return [] }
        try events.authorize()
        let items = Events.elements(try events.get(DescType(selection), of: .null()))
        return try items.compactMap { item in
            guard let text = try events.get(DescType(address), of: item)?.stringValue,
                  let url = URL(string: text), url.isFileURL else { return nil }
            return url
        }
    }
}
