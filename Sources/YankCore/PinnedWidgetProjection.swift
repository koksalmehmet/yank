// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if canImport(Darwin)
import Foundation

struct PinnedWidgetProjection: Codable, Sendable {
    enum Error: Swift.Error, Equatable {
        case encodedSizeExceeded(Int)
        case invalidFile
        case unsupportedVersion(Int)
    }

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let type: ClipboardItemType
        let timestamp: Date
        let sourceApp: String?
        let textExcerpt: String?

        var clipboardItem: ClipboardItem {
            ClipboardItem(
                id: id,
                type: type,
                timestamp: timestamp,
                sourceApp: sourceApp,
                textContent: textExcerpt,
                isPinned: true,
                modifiedAt: timestamp
            )
        }
    }

    private struct Payload: Codable {
        let version: Int
        let generatedAt: Date
        let entries: [Entry]
    }

    static let currentVersion = 1
    static let filename = "pinned-widget-v1.json"
    static let defaultMaxItems = 12
    static let defaultMaxEncodedBytes = 32 * 1_024
    private static let maxExcerptLength = 240

    let version: Int
    let generatedAt: Date
    let entries: [Entry]
    private var encodedByteLimit: Int

    var items: [ClipboardItem] { entries.map(\.clipboardItem) }

    init(
        items: [ClipboardItem],
        generatedAt: Date = Date(),
        maxItems: Int = defaultMaxItems,
        maxEncodedBytes: Int = defaultMaxEncodedBytes
    ) {
        self.version = Self.currentVersion
        self.generatedAt = generatedAt
        self.encodedByteLimit = max(0, maxEncodedBytes)

        let pinned = items
            .filter { !$0.isDeleted && $0.isPinned }
            .sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        let itemLimit = max(0, maxItems)
        let encoder = JSONEncoder()
        let emptyPayload = Payload(version: version, generatedAt: generatedAt, entries: [])
        var encodedBytes = (try? encoder.encode(emptyPayload).count) ?? Int.max
        var projected: [Entry] = []
        projected.reserveCapacity(min(itemLimit, pinned.count))

        for item in pinned {
            guard projected.count < itemLimit, encodedBytes < encodedByteLimit else { break }
            let textExcerpt: String?
            switch item.type {
            case .text:
                guard let raw = item.textContent, !raw.isEmpty else { continue }
                textExcerpt = String(raw.prefix(Self.maxExcerptLength))
            case .image:
                textExcerpt = nil
            }
            let entry = Entry(
                id: item.id,
                type: item.type,
                timestamp: item.timestamp,
                sourceApp: item.sourceApp,
                textExcerpt: textExcerpt
            )
            guard let entryBytes = try? encoder.encode(entry).count else { continue }
            let separatorBytes = projected.isEmpty ? 0 : 1
            let additionalBytes = entryBytes + separatorBytes
            guard encodedBytes <= encodedByteLimit,
                  additionalBytes <= encodedByteLimit - encodedBytes else { break }
            projected.append(entry)
            encodedBytes += additionalBytes
        }
        self.entries = projected
    }

    private init(payload: Payload, encodedByteLimit: Int) throws {
        guard payload.version == Self.currentVersion else {
            throw Error.unsupportedVersion(payload.version)
        }
        self.version = payload.version
        self.generatedAt = payload.generatedAt
        self.entries = payload.entries
        self.encodedByteLimit = encodedByteLimit
    }

    init(from decoder: Decoder) throws {
        try self.init(
            payload: Payload(from: decoder),
            encodedByteLimit: Self.defaultMaxEncodedBytes
        )
    }

    func encode(to encoder: Encoder) throws {
        try payload.encode(to: encoder)
    }

    func encoded(using encoder: JSONEncoder = JSONEncoder()) throws -> Data {
        let data = try encoder.encode(payload)
        guard data.count <= encodedByteLimit else {
            throw Error.encodedSizeExceeded(encodedByteLimit)
        }
        return data
    }

    func write(
        to url: URL,
        options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    ) throws {
        try encoded().write(to: url, options: options)
    }

    static func currentGeneration(for url: URL) -> UInt64 {
        PinnedWidgetProjectionCoordinator.shared.currentGeneration(for: url)
    }

    @discardableResult
    func writeIfCurrent(
        to url: URL,
        expectedGeneration: UInt64,
        options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    ) throws -> Bool {
        try PinnedWidgetProjectionCoordinator.shared.writeIfCurrent(
            self,
            to: url,
            expectedGeneration: expectedGeneration,
            options: options
        )
    }

    static func clear(
        at url: URL,
        options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    ) throws {
        try PinnedWidgetProjectionCoordinator.shared.clear(at: url, options: options)
    }

    static func load(
        from url: URL,
        maxEncodedBytes: Int = defaultMaxEncodedBytes
    ) throws -> Self {
        let byteLimit = max(0, maxEncodedBytes)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let fileSize = values.fileSize else {
            throw Error.invalidFile
        }
        guard fileSize <= byteLimit else { throw Error.encodedSizeExceeded(byteLimit) }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var projection = try JSONDecoder().decode(Self.self, from: data)
        projection.encodedByteLimit = byteLimit
        return projection
    }

    private var payload: Payload {
        Payload(version: version, generatedAt: generatedAt, entries: entries)
    }
}

private final class PinnedWidgetProjectionCoordinator: @unchecked Sendable {
    static let shared = PinnedWidgetProjectionCoordinator()

    // Serializes projection writes and clears so an older queued write cannot overwrite an App Lock clear.
    private let lock = NSLock()
    private var generations: [URL: UInt64] = [:]

    func currentGeneration(for url: URL) -> UInt64 {
        let key = Self.key(for: url)
        lock.lock()
        defer { lock.unlock() }
        return generations[key, default: 0]
    }

    func writeIfCurrent(
        _ projection: PinnedWidgetProjection,
        to url: URL,
        expectedGeneration: UInt64,
        options: Data.WritingOptions
    ) throws -> Bool {
        let key = Self.key(for: url)
        lock.lock()
        defer { lock.unlock() }
        guard generations[key, default: 0] == expectedGeneration else { return false }
        try projection.write(to: url, options: options)
        return true
    }

    func clear(at url: URL, options: Data.WritingOptions) throws {
        let key = Self.key(for: url)
        lock.lock()
        defer { lock.unlock() }
        generations[key, default: 0] &+= 1
        try PinnedWidgetProjection(items: []).write(to: url, options: options)
    }

    private static func key(for url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }
}
#endif
