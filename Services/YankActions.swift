// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Darwin
import Foundation

enum YankActionKey: String, Sendable {
    case app, query, folder, files, text, title, date, name, limit
    case x, y, width, height, placement, menu, duration, url, path, start, end

    var label: String {
        switch self {
        case .app: "App"
        case .query: "Search"
        case .folder: "Folder"
        case .files: "Files"
        case .text: "Text"
        case .title: "Reminder"
        case .date: "Due"
        case .name: "Shortcut"
        case .limit: "Limit"
        case .x: "X"
        case .y: "Y"
        case .width: "Width"
        case .height: "Height"
        case .placement: "Place"
        case .menu: "Menu"
        case .duration: "Duration"
        case .url: "Link"
        case .path: "File"
        case .start: "Start"
        case .end: "End"
        }
    }
}

enum YankActionKind: String, Sendable {
    case string, number, files, app, date
}

struct YankActionInput: Sendable {
    let kind: YankActionKind
    let optional: Bool

    init(_ kind: YankActionKind, optional: Bool = false) {
        self.kind = kind
        self.optional = optional
    }
}

enum YankActionOutputKind: String, Sendable {
    case text, files, none
}

struct YankAction: Sendable {
    let title: String
    let description: String
    let icon: String
    let inputs: [YankActionKey: YankActionInput]
    let output: YankActionOutputKind
    let effect: YankActionEffect

    init(
        _ title: String, _ description: String, _ icon: String, _ inputs: [YankActionKey: YankActionInput],
        output: YankActionOutputKind = .none, effect: YankActionEffect = .reads
    ) {
        self.title = title
        self.description = description
        self.icon = icon
        self.inputs = inputs
        self.output = output
        self.effect = effect
    }

    var orderedKeys: [YankActionKey] { inputs.keys.sorted { $0.rawValue < $1.rawValue } }
}

enum YankActionOutput: Sendable {
    case none, text(String), files([URL])
}

struct YankPlanError: LocalizedError, Sendable {
    let message: String
    let offerTool: Bool

    init(_ message: String, offerTool: Bool = false) {
        self.message = message
        self.offerTool = offerTool
    }

    var errorDescription: String? { message }
    static let outsideHome = Self("Files must be inside your home folder.")
}

struct YankPlanFiles: Sendable {
    let home: URL
    private let homePath: String

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home.standardizedFileURL.resolvingSymlinksInPath()
        homePath = home.standardizedFileURL.path
    }

    func file(_ path: String) throws -> URL {
        let expanded = if path.hasPrefix("~/") {
            home.path + "/" + String(path.dropFirst(2))
        } else if path == "~" {
            home.path
        } else {
            path
        }
        guard expanded.hasPrefix("/"), !expanded.split(separator: "/").contains(".."),
              !expanded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw YankPlanError.outsideHome
        }
        return try checked(URL(fileURLWithPath: expanded))
    }

    func checked(_ url: URL) throws -> URL {
        guard url.isFileURL, url.host == nil || url.host == "localhost" else { throw YankPlanError.outsideHome }
        let path = url.standardizedFileURL.path
        let base = home.path
        let relative: Substring
        if path == base || path == homePath {
            return home
        } else if path.hasPrefix(base + "/") {
            relative = path.dropFirst(base.count + 1)
        } else if path.hasPrefix(homePath + "/") {
            relative = path.dropFirst(homePath.count + 1)
        } else {
            throw YankPlanError.outsideHome
        }
        var current = home
        for component in relative.split(separator: "/") {
            current.appendPathComponent(String(component))
            var status = stat()
            if lstat(current.path, &status) == 0 {
                guard status.st_mode & S_IFMT != S_IFLNK else { throw YankPlanError.outsideHome }
            } else if errno != ENOENT {
                throw YankPlanError("Could not verify the file’s location.")
            }
        }
        return current
    }

    func list(_ urls: [URL]) throws -> [URL] {
        let checked = try urls.map(checked)
        guard !checked.contains(where: { $0.path == home.path }) else { throw YankPlanError.outsideHome }
        guard Set(checked.map(\.path)).count == checked.count else {
            throw YankPlanError("A file was listed more than once.")
        }
        return checked
    }

    func label(for url: URL) -> String {
        let path = url.path
        if path == home.path { return "~" }
        return path.hasPrefix(home.path + "/") ? "~" + path.dropFirst(home.path.count) : path
    }
}

struct YankUndoStep {
    let reverse: @MainActor () async throws -> Void

    init(_ reverse: @escaping @MainActor () async throws -> Void) {
        self.reverse = reverse
    }
}

@MainActor
final class YankUndoBatch {
    private var steps: [YankUndoStep] = []
    private var isUndoing = false

    var isEmpty: Bool { steps.isEmpty }
    var count: Int { steps.count }

    func append(_ step: YankUndoStep) { steps.append(step) }

    func undo() async -> [String] {
        guard !isUndoing else { return [] }
        isUndoing = true
        defer { isUndoing = false }
        var errors: [String] = []
        var retry: [YankUndoStep] = []
        while let step = steps.popLast() {
            do {
                try await step.reverse()
            } catch {
                Log.app.warning("Could not undo a Yank action: \(error.localizedDescription, privacy: .private)")
                retry.append(step)
                errors.append(error.localizedDescription)
            }
        }
        steps = Array(retry.reversed())
        return errors
    }
}
