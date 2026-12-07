// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// One entry of Saved: a name, optional keyword, optional group and the content to paste or open.
/// Saved replaces pins, snippets, quicklinks, bookmarks, tags and aliases. A text item syncs as a
/// snippet record and a link item as a quicklink record, so builds that predate Saved keep reading
/// and writing the same records.
public struct SavedItem: Equatable, Identifiable, Sendable {
    public enum Kind: Sendable {
        /// Content that is pasted.
        case text
        /// An address that is opened. It may hold a `{query}` blank.
        case link
    }

    public let id: UUID
    public let kind: Kind
    public let name: String
    public let keyword: String?
    public let content: String
    public let group: String?
    public let createdAt: Date

    /// Whether the address has a `{query}` blank that the person fills in.
    public var takesQuery: Bool { kind == .link && content.contains(LauncherQuicklink.queryPlaceholder) }

    init(_ snippet: LauncherSnippet) {
        id = snippet.id
        kind = .text
        name = snippet.name
        keyword = snippet.keyword
        content = snippet.text
        group = snippet.group
        createdAt = snippet.createdAt
    }

    init(_ link: LauncherQuicklink) {
        id = link.id
        kind = .link
        name = link.name
        keyword = link.keyword
        content = link.address
        group = link.group
        createdAt = link.createdAt
    }

    /// A link is one word with a scheme and `://` that forms an address. Anything else is text.
    public static func kind(of content: String) -> Kind {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("://"), !trimmed.contains(where: \.isWhitespace),
              LauncherQuicklink.url(address: trimmed, query: "query") != nil
        else { return .text }
        return .link
    }

    /// A group name as stored: trimmed, and absent when blank.
    public static func normalizedGroup(_ group: String?) -> String? {
        guard let trimmed = group?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// A deleted Saved item and when it was deleted, kept for Undo.
public enum SavedRemoval: Equatable, Sendable {
    case text(LauncherSnippet, deletedAt: Date)
    case link(LauncherQuicklink, deletedAt: Date)

    public var id: UUID {
        switch self {
        case .text(let snippet, _): snippet.id
        case .link(let link, _): link.id
        }
    }
}
