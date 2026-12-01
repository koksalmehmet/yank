// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct LauncherCommand: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let provider: String
        public let name: String

        public init(provider: String, name: String) {
            self.provider = provider
            self.name = name
        }

        var storageKey: String { "\(provider)/\(name)" }
    }

    public struct Action: Identifiable, Equatable, Sendable {
        public static let open = Self(id: "open", title: "Open")
        public static let paste = Self(id: "paste", title: "Paste")
        public static let copy = Self(id: "copy", title: "Copy")
        static let edit = Self(id: "edit", title: "Edit")
        static let delete = Self(id: "delete", title: "Delete")
        static let quit = Self(id: "quit", title: "Quit")
        static let forceQuit = Self(id: "forceQuit", title: "Force Quit")
        static let run = Self(id: "run", title: "Run")

        public let id: String
        public let title: String
    }

    public let id: ID
    public let title: String
    public let subtitle: String?
    let keywords: [String]
    public let defaultAction: Action
    let otherActions: [Action]
    var hasStableIdentity: Bool

    init(
        id: ID, title: String, subtitle: String?, keywords: [String], defaultAction: Action,
        otherActions: [Action], hasStableIdentity: Bool = true
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.defaultAction = defaultAction
        self.otherActions = otherActions
        self.hasStableIdentity = hasStableIdentity
    }

    public init(id: ID, title: String, subtitle: String? = nil, keywords: [String] = [], defaultAction: Action) {
        self.init(id: id, title: title, subtitle: subtitle, keywords: keywords,
                  defaultAction: defaultAction, otherActions: [])
    }
}
