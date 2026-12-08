// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if SWIFT_PACKAGE
import YankSync
#endif

/// A short message between a person's own devices, in the `notices` collection. It never changes after it
/// is written. The shape is `docs/SYNC-ITEMS.md`, "Notices".
public struct Notice: Equatable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Sendable {
        case keepAwake = "keep-awake"
        case meeting
        case typedText = "typed-text"
    }

    public static let maxTitleCharacters = 64
    public static let maxBodyCharacters = 240
    public static let maxTypedTextCharacters = 4_096
    /// How long an alert stays valid.
    public static let alertLifetime: TimeInterval = 24 * 60 * 60
    /// How long typed text stays valid. It is meant for the moment, not for later.
    public static let typedTextLifetime: TimeInterval = 5 * 60

    public let id: UUID
    /// The type as written. A type this build does not know is kept and ignored.
    public let typeName: String
    /// The sending device's id as 32 lowercase hex digits.
    public let from: String
    /// The receiving device's id, or `nil` for every device.
    public let to: String?
    public let createdAt: Date
    public let expires: Date
    public let title: String?
    public let body: String?
    public let text: String?
    public let detail: ItemJSON?
    /// Keys this build does not know, kept so a rewrite loses nothing.
    public let unknown: [String: ItemJSON]

    public var kind: Kind? { Kind(rawValue: typeName) }

    public func isExpired(at now: Date) -> Bool { expires <= now }

    /// Whether the device with this id acts on the notice.
    public func isAddressed(to device: String) -> Bool { to == nil || to == device }

    public init(id: UUID = UUID(), typeName: String, from: String, to: String?, createdAt: Date, expires: Date,
                title: String?, body: String?, text: String?, detail: ItemJSON?,
                unknown: [String: ItemJSON] = [:]) {
        self.id = id
        self.typeName = typeName
        self.from = from
        self.to = to
        self.createdAt = createdAt
        self.expires = expires
        self.title = title.map { $0.prefix(scalars: Self.maxTitleCharacters) }
        self.body = body.map { $0.prefix(scalars: Self.maxBodyCharacters) }
        self.text = text.map { $0.prefix(scalars: Self.maxTypedTextCharacters) }
        self.detail = detail
        self.unknown = unknown
    }

    public static func alert(_ kind: Kind, from: String, to: String?, title: String, body: String,
                             detail: ItemJSON?, now: Date) -> Self {
        Self(typeName: kind.rawValue, from: from, to: to, createdAt: now,
             expires: now.addingTimeInterval(alertLifetime), title: title, body: body, text: nil, detail: detail)
    }

    /// Text typed on a phone, for one computer to type where its cursor is.
    public static func typedText(_ text: String, from: String, to: String, now: Date) -> Self {
        Self(typeName: Kind.typedText.rawValue, from: from, to: to, createdAt: now,
             expires: now.addingTimeInterval(typedTextLifetime), title: nil, body: nil, text: text, detail: nil)
    }
}

/// A notice as the store holds it: live, or deleted for good.
public enum NoticeEntry: Equatable, Sendable, Identifiable {
    case live(Notice)
    case deleted(id: UUID, at: Date)

    public var id: UUID {
        switch self {
        case .live(let notice): notice.id
        case .deleted(let id, _): id
        }
    }

    /// A deletion wins over the live copy, and the earlier of two deletions stands.
    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        switch (a, b) {
        case (.deleted(let id, let first), .deleted(_, let second)): .deleted(id: id, at: min(first, second))
        case (.deleted, .live): a
        case (.live, .deleted): b
        case (.live, .live): a
        }
    }
}

/// Notices kept in a store the sync reads and replaces whole.
@MainActor
public protocol NoticeSyncStore: AnyObject {
    var noticesForSync: [NoticeEntry] { get }
    func replaceNoticesForSync(_ entries: [NoticeEntry]) throws
}
