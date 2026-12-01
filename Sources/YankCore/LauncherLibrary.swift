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

    public mutating func saveSnippet(id: UUID, name: String, keyword: String?, text: String, now: Date)
        throws(LauncherLibraryError) {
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

        if let index {
            allSnippets[index].update(name: name, keyword: savedKeyword, text: text, now: now)
        } else {
            allSnippets.append(.init(id: id, name: name, keyword: savedKeyword, text: text, now: now))
            allSnippets.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        }
    }

    mutating func saveQuicklink(id: UUID, name: String, address: String, now: Date) throws(LauncherLibraryError) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw .emptyName }
        guard LauncherQuicklink.url(address: address, query: "query") != nil else { throw .invalidAddress }

        if let index = allQuicklinks.firstIndex(where: { $0.id == id }) {
            guard !allQuicklinks[index].isDeleted else { throw .itemDeleted }
            allQuicklinks[index].update(name: name, address: address, now: now)
        } else {
            allQuicklinks.append(.init(id: id, name: name, address: address, now: now))
            allQuicklinks.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        }
    }

    func validatedKeyword(_ value: String, for id: UUID) throws(LauncherLibraryError) -> String? {
        let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return nil }
        guard !keyword.contains(where: \.isWhitespace) else { throw .keywordHasSpace }
        if let other = snippet(withKeyword: keyword), other.id != id {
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

    private var keywordOwners: [[Character]: LauncherSnippet] {
        var owners: [[Character]: LauncherSnippet] = [:]
        for snippet in snippets {
            guard let keyword = snippet.keyword else { continue }
            let folded = LauncherSearchText(keyword).characters
            if let owner = owners[folded] {
                let candidateTime = snippet.keywordField.changedAt
                let ownerTime = owner.keywordField.changedAt
                guard candidateTime > ownerTime
                    || (candidateTime == ownerTime && snippet.id.uuidString < owner.id.uuidString) else { continue }
            }
            owners[folded] = snippet
        }
        return owners
    }

    func snippet(withKeyword keyword: String) -> LauncherSnippet? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return keywordOwners[LauncherSearchText(trimmed).characters]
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
        quicklinks.map { quicklink in
            LauncherCommand(
                id: .init(provider: Self.quicklinkProvider, name: quicklink.id.uuidString),
                title: quicklink.name,
                subtitle: quicklink.address,
                keywords: [],
                defaultAction: .open,
                otherActions: [.edit, .delete]
            )
        }
    }
}
