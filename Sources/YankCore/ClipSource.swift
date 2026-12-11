// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public struct ClipSource: Equatable, Codable, Sendable {
    static let maximumLength = 2_048

    public let url: URL
    public let displayName: String
    public let storedValue: String

    public init?(documentAddress: String) {
        guard documentAddress.scalarCount <= Self.maximumLength,
              let url = URL(string: documentAddress, encodingInvalidCharacters: false) else { return nil }
        switch url.scheme?.lowercased() {
        case "file":
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  (components.host ?? "").isEmpty || components.host?.lowercased() == "localhost",
                  components.user == nil, components.password == nil, components.port == nil,
                  components.query == nil, components.fragment == nil,
                  let path = components.percentEncodedPath.removingPercentEncoding,
                  let source = Self(filePath: path) else { return nil }
            self = source
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return nil }
            self.init(url: url, displayName: host, storedValue: documentAddress)
        default:
            return nil
        }
    }

    public init?(filePath: String) {
        guard filePath.hasPrefix("/"), filePath.scalarCount <= Self.maximumLength,
              !filePath.utf8.contains(0) else { return nil }
        let url = URL(filePath: filePath, directoryHint: .inferFromPath)
        self.init(url: url, displayName: url.lastPathComponent, storedValue: filePath)
    }

    private init(url: URL, displayName: String, storedValue: String) {
        self.url = url
        self.displayName = displayName
        self.storedValue = storedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        let source = value.hasPrefix("/") ? Self(filePath: value) : Self(documentAddress: value)
        guard let source else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid clip source.")
        }
        self = source
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storedValue)
    }
}

public struct ClipSourceStore: Equatable, Codable, Sendable {
    public struct Entry: Equatable, Codable, Sendable {
        public let source: ClipSource?
        public let changedAt: Date

        public init(source: ClipSource?, changedAt: Date) {
            self.source = source
            self.changedAt = changedAt
        }

        private var versionTime: Double { (changedAt.timeIntervalSince1970 * 1_000).rounded() }

        public func matchesVersion(of other: Self) -> Bool {
            guard versionTime == other.versionTime else { return false }
            if let source, let otherSource = other.source {
                return source.storedValue.utf8.elementsEqual(otherSource.storedValue.utf8)
            }
            return source == nil && other.source == nil
        }

        public static func reconcile(_ local: Self, _ remote: Self) -> Self {
            if local.versionTime != remote.versionTime { return local.versionTime > remote.versionTime ? local : remote }
            guard let left = local.source else { return local }
            guard let right = remote.source else { return remote }
            return left.storedValue.utf8.lexicographicallyPrecedes(right.storedValue.utf8) ? remote : local
        }
    }

    private var sources: [UUID: Entry] = [:]

    public init() {}

    var isEmpty: Bool { sources.isEmpty }

    func source(for id: UUID) -> ClipSource? { sources[id]?.source }

    public func entry(for id: UUID) -> Entry? { sources[id] }

    @discardableResult
    mutating func set(_ source: ClipSource, for id: UUID, at date: Date = Date()) -> Bool {
        guard source != sources[id]?.source else { return false }
        sources[id] = Entry(source: source, changedAt: date)
        return true
    }

    @discardableResult
    mutating func remove(_ id: UUID, at date: Date = Date()) -> Bool {
        guard sources[id]?.source != nil else { return false }
        sources[id] = Entry(source: nil, changedAt: date)
        return true
    }

    public mutating func merge(_ entry: Entry, for id: UUID) {
        sources[id] = sources[id].map { Entry.reconcile($0, entry) } ?? entry
    }

    public mutating func keepOnly(_ ids: Set<UUID>) -> Bool {
        let retained = sources.filter { ids.contains($0.key) }
        guard retained.count != sources.count else { return false }
        sources = retained
        return true
    }
}

@MainActor
public protocol ClipSourceSyncStore: AnyObject {
    var sourcesForSync: ClipSourceStore? { get }
    func replaceSourcesForSync(_ sources: ClipSourceStore) throws
    func prepareSourcesForCloudSync() async throws
    func replaceSourcesFromCloudSync(_ sources: ClipSourceStore) async throws
}

public extension ClipSourceSyncStore {
    func prepareSourcesForCloudSync() async throws {}
    func replaceSourcesFromCloudSync(_ sources: ClipSourceStore) async throws { try replaceSourcesForSync(sources) }
}

public extension Notification.Name {
    static let yankClipSourcesChanged = Notification.Name("yankClipSourcesChanged")
}
