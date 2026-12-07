// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

@MainActor
public protocol LauncherLibrarySyncStore: AnyObject {
    var libraryForSync: LauncherLibrary { get }
    func prepareLibraryForCloudSync() async throws
    func replaceLibraryFromCloudSync(_ library: LauncherLibrary) async throws
    func prepareLibraryForSync() throws
    func replaceLibraryForSync(_ library: LauncherLibrary) throws
}

public extension LauncherLibrarySyncStore {
    func prepareLibraryForSync() throws {}
    func prepareLibraryForCloudSync() async throws { try prepareLibraryForSync() }
    func replaceLibraryFromCloudSync(_ library: LauncherLibrary) async throws { try replaceLibraryForSync(library) }
}

public extension Notification.Name {
    static let yankLauncherLibraryChanged = Notification.Name("yankLauncherLibraryChanged")
}

public struct LauncherField<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public internal(set) var value: Value
    public let changedAt: Date

    public init(value: Value, changedAt: Date) {
        self.value = value
        self.changedAt = changedAt
    }

    mutating func update(_ value: Value, now: Date, orderedBy precedes: (Value, Value) -> Bool) {
        if precedes(self.value, value) || precedes(value, self.value) {
            self = Self(value: value, changedAt: launcherMutationTime(now, after: changedAt))
        }
    }

    static func reconcile(_ a: Self, _ b: Self, orderedBy precedes: (Value, Value) -> Bool) -> Self {
        if a.changedAt != b.changedAt { return a.changedAt > b.changedAt ? a : b }
        return precedes(a.value, b.value) ? b : a
    }

    func matches(_ other: Self, orderedBy precedes: (Value, Value) -> Bool) -> Bool {
        changedAt == other.changedAt && !precedes(value, other.value) && !precedes(other.value, value)
    }
}

private func launcherMutationTime(_ now: Date, after previous: Date) -> Date {
    let millisecondsPerSecond: TimeInterval = 1_000
    let previousMilliseconds = (previous.timeIntervalSince1970 * millisecondsPerSecond).rounded()
    let next = Date(timeIntervalSince1970: (previousMilliseconds + 1) / millisecondsPerSecond)
    return max(now, next)
}

func launcherTextPrecedes(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

func launcherKeywordPrecedes(_ a: String?, _ b: String?) -> Bool {
    guard let b else { return false }
    guard let a else { return true }
    return launcherTextPrecedes(a, b)
}

func launcherDeletionPrecedes(_ a: Bool, _ b: Bool) -> Bool {
    !a && b
}

public enum LauncherLibraryError: Error, Equatable {
    case emptyName
    case emptyText
    case keywordInUse(by: String)
    case keywordHasSpace
    case invalidAddress
    case itemDeleted
}

public struct LauncherLibrary: Equatable, Codable, Sendable {
    public static let snippetProvider = "snippets"
    public static let sharedSnippetProvider = "shared-snippets"
    public static let quicklinkProvider = "quicklinks"
    private static let fileVersion = 1

    public private(set) var allSnippets: [LauncherSnippet]
    public private(set) var allQuicklinks: [LauncherQuicklink]

    public var snippets: [LauncherSnippet] { allSnippets.filter { !$0.isDeleted } }
    public var quicklinks: [LauncherQuicklink] { allQuicklinks.filter { !$0.isDeleted } }

    private enum CodingKeys: String, CodingKey {
        case version
        case snippets
        case quicklinks
    }

    public init(allSnippets: [LauncherSnippet] = [], allQuicklinks: [LauncherQuicklink] = []) {
        self.allSnippets = Dictionary(
            allSnippets.map { ($0.id, $0) }, uniquingKeysWith: LauncherSnippet.reconcile
        ).values.sorted { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        self.allQuicklinks = Dictionary(
            allQuicklinks.map { ($0.id, $0) }, uniquingKeysWith: LauncherQuicklink.reconcile
        ).values.sorted { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.fileVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Unsupported launcher library version."
            )
        }
        self.init(
            allSnippets: try container.decode([LauncherSnippet].self, forKey: .snippets),
            allQuicklinks: try container.decode([LauncherQuicklink].self, forKey: .quicklinks)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.fileVersion, forKey: .version)
        try container.encode(allSnippets, forKey: .snippets)
        try container.encode(allQuicklinks, forKey: .quicklinks)
    }

    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        Self(allSnippets: a.allSnippets + b.allSnippets, allQuicklinks: a.allQuicklinks + b.allQuicklinks)
    }

    private static func createdFirst(_ a: Date, _ aID: UUID, _ b: Date, _ bID: UUID) -> Bool {
        a != b ? a < b : aID.uuidString < bID.uuidString
    }

    public mutating func saveSnippet(
        id: UUID, name: String, keyword: String?, text: String, group: String? = nil, now: Date
    ) throws(LauncherLibraryError) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .emptyName }
        guard !text.allSatisfy(\.isWhitespace) else { throw .emptyText }

        let index = allSnippets.firstIndex { $0.id == id }
        let existing = index.map { allSnippets[$0] }
        guard existing?.isDeleted != true else { throw .itemDeleted }
        let savedKeyword: String?
        if let keyword {
            savedKeyword = try validatedKeyword(keyword, for: id)
        } else {
            savedKeyword = existing?.keyword
        }
        let savedGroup = group.map { SavedItem.normalizedGroup($0) } ?? existing?.group

        if let index {
            allSnippets[index].update(name: name, keyword: savedKeyword, text: text, group: savedGroup, now: now)
        } else {
            allSnippets.append(.init(id: id, name: name, keyword: savedKeyword, text: text, group: savedGroup, now: now))
            allSnippets.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        }
    }

    mutating func saveQuicklink(
        id: UUID, name: String, address: String, keyword: String? = nil, group: String? = nil, now: Date
    ) throws(LauncherLibraryError) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .emptyName }
        guard LauncherQuicklink.url(address: address, query: "query") != nil else { throw .invalidAddress }

        let index = allQuicklinks.firstIndex { $0.id == id }
        let existing = index.map { allQuicklinks[$0] }
        guard existing?.isDeleted != true else { throw .itemDeleted }
        let savedKeyword: String?
        if let keyword {
            savedKeyword = try validatedKeyword(keyword, for: id)
        } else {
            savedKeyword = existing?.keyword
        }
        let savedGroup = group.map { SavedItem.normalizedGroup($0) } ?? existing?.group

        if let index {
            allQuicklinks[index].update(name: name, address: address, keyword: savedKeyword, group: savedGroup, now: now)
        } else {
            allQuicklinks.append(.init(id: id, name: name, address: address, keyword: savedKeyword, group: savedGroup, now: now))
            allQuicklinks.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        }
    }

    func validatedKeyword(_ value: String, for id: UUID) throws(LauncherLibraryError) -> String? {
        let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return nil }
        guard !keyword.contains(where: \.isWhitespace) else { throw .keywordHasSpace }
        if let other = keywordOwner(of: keyword), other.id != id {
            throw .keywordInUse(by: other.name)
        }
        return keyword
    }

    public mutating func deleteSnippet(_ id: UUID, now: Date) -> (item: LauncherSnippet, deletedAt: Date)? {
        guard let index = allSnippets.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return nil }
        let original = allSnippets[index]
        let deletedAt = launcherMutationTime(now, after: original.deletion.changedAt)
        allSnippets[index].delete(now: deletedAt)
        return (original, deletedAt)
    }

    mutating func deleteQuicklink(_ id: UUID, now: Date) -> (item: LauncherQuicklink, deletedAt: Date)? {
        guard let index = allQuicklinks.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return nil }
        let original = allQuicklinks[index]
        let deletedAt = launcherMutationTime(now, after: original.deletion.changedAt)
        allQuicklinks[index].delete(now: deletedAt)
        return (original, deletedAt)
    }

    @discardableResult
    mutating func undoDelete(_ snippet: LauncherSnippet, deletedAt: Date, now: Date) -> Bool {
        guard !snippet.isDeleted,
              let index = allSnippets.firstIndex(where: {
                  $0.id == snippet.id && $0.isDeleted && $0.deletion.changedAt == deletedAt
              }) else { return false }
        allSnippets[index].restore(snippet, now: launcherMutationTime(now, after: deletedAt))
        return true
    }

    @discardableResult
    mutating func undoDelete(_ link: LauncherQuicklink, deletedAt: Date, now: Date) -> Bool {
        guard !link.isDeleted,
              let index = allQuicklinks.firstIndex(where: {
                  $0.id == link.id && $0.isDeleted && $0.deletion.changedAt == deletedAt
              }) else { return false }
        allQuicklinks[index].restore(link, now: launcherMutationTime(now, after: deletedAt))
        return true
    }

    /// Every live Saved item, oldest first: text snippets and links together.
    public var savedItems: [SavedItem] {
        (snippets.map { SavedItem($0) } + quicklinks.map { SavedItem($0) })
            .sorted { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
    }

    /// The group names in use, in alphabetical order.
    public var savedGroups: [String] {
        Set(savedItems.compactMap(\.group)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// The Saved item that owns a keyword, or `nil` when no live item claims it.
    public func savedItem(withKeyword keyword: String) -> SavedItem? {
        guard let owner = keywordOwner(of: keyword) else { return nil }
        return savedItems.first { $0.id == owner.id }
    }

    /// Creates or edits a Saved item and returns its identifier. A blank keyword or group clears it.
    /// Editing content so that it changes between text and a link ends the old record and starts a
    /// new one, because a record never moves between the snippet and quicklink collections.
    @discardableResult
    public mutating func saveItem(
        id: UUID?, name: String, keyword: String?, content: String, group: String?, now: Date
    ) throws(LauncherLibraryError) -> UUID {
        let kind = SavedItem.kind(of: content)
        let body = kind == .link ? content.trimmingCharacters(in: .whitespacesAndNewlines) : content
        let keyword = keyword ?? ""
        let group = group ?? ""
        guard let id else {
            let fresh = UUID()
            try save(kind: kind, id: fresh, name: name, keyword: keyword, content: body, group: group, now: now)
            return fresh
        }
        guard let existing = savedItems.first(where: { $0.id == id }) else {
            guard !allSnippets.contains(where: { $0.id == id }), !allQuicklinks.contains(where: { $0.id == id }) else {
                throw .itemDeleted
            }
            try save(kind: kind, id: id, name: name, keyword: keyword, content: body, group: group, now: now)
            return id
        }
        guard existing.kind != kind else {
            try save(kind: kind, id: id, name: name, keyword: keyword, content: body, group: group, now: now)
            return id
        }
        var next = self
        _ = next.deleteSavedItem(id, now: now)
        let replacement = UUID()
        try next.save(kind: kind, id: replacement, name: name, keyword: keyword, content: body, group: group, now: now)
        self = next
        return replacement
    }

    private mutating func save(
        kind: SavedItem.Kind, id: UUID, name: String, keyword: String, content: String, group: String, now: Date
    ) throws(LauncherLibraryError) {
        switch kind {
        case .text: try saveSnippet(id: id, name: name, keyword: keyword, text: content, group: group, now: now)
        case .link: try saveQuicklink(id: id, name: name, address: content, keyword: keyword, group: group, now: now)
        }
    }

    /// Deletes a Saved item and returns what Undo needs.
    public mutating func deleteSavedItem(_ id: UUID, now: Date) -> SavedRemoval? {
        if let removed = deleteSnippet(id, now: now) { return .text(removed.item, deletedAt: removed.deletedAt) }
        if let removed = deleteQuicklink(id, now: now) { return .link(removed.item, deletedAt: removed.deletedAt) }
        return nil
    }

    /// Brings a deleted Saved item back, unless something newer has happened to it.
    @discardableResult
    public mutating func undoDelete(_ removal: SavedRemoval, now: Date) -> Bool {
        switch removal {
        case .text(let snippet, let deletedAt): undoDelete(snippet, deletedAt: deletedAt, now: now)
        case .link(let link, let deletedAt): undoDelete(link, deletedAt: deletedAt, now: now)
        }
    }

    private struct KeywordClaim {
        let id: UUID
        let name: String
        let keyword: String
        let changedAt: Date
    }

    private var keywordOwners: [[Character]: KeywordClaim] {
        let claims = snippets.compactMap { item in
            item.keyword.map { KeywordClaim(id: item.id, name: item.name, keyword: $0, changedAt: item.keywordField.changedAt) }
        } + quicklinks.compactMap { item in
            item.keyword.map { KeywordClaim(id: item.id, name: item.name, keyword: $0, changedAt: item.keywordField.changedAt) }
        }
        var owners: [[Character]: KeywordClaim] = [:]
        for claim in claims {
            let folded = LauncherSearchText(claim.keyword).characters
            if let owner = owners[folded] {
                guard claim.changedAt > owner.changedAt
                    || (claim.changedAt == owner.changedAt && claim.id.uuidString < owner.id.uuidString) else { continue }
            }
            owners[folded] = claim
        }
        return owners
    }

    private func keywordOwner(of keyword: String) -> KeywordClaim? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return keywordOwners[LauncherSearchText(trimmed).characters]
    }

    func snippet(withKeyword keyword: String) -> LauncherSnippet? {
        guard let owner = keywordOwner(of: keyword) else { return nil }
        return snippets.first { $0.id == owner.id }
    }

    public var snippetCommands: [LauncherCommand] {
        let owners = Set(keywordOwners.values.map(\.id))
        return snippets.map { snippet in
            LauncherCommand(
                id: .init(provider: Self.snippetProvider, name: snippet.id.uuidString),
                title: snippet.name,
                subtitle: snippet.previewLine,
                keywords: owners.contains(snippet.id) ? snippet.keyword.map { [$0] } ?? [] : [],
                defaultAction: .paste,
                otherActions: [.copy, .edit, .delete]
            )
        }
    }

    public var quicklinkCommands: [LauncherCommand] {
        let owners = Set(keywordOwners.values.map(\.id))
        return quicklinks.map { quicklink in
            LauncherCommand(
                id: .init(provider: Self.quicklinkProvider, name: quicklink.id.uuidString),
                title: quicklink.name,
                subtitle: quicklink.address,
                keywords: owners.contains(quicklink.id) ? quicklink.keyword.map { [$0] } ?? [] : [],
                defaultAction: .open,
                otherActions: [.edit, .delete]
            )
        }
    }
}
