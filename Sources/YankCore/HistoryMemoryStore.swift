// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
#if canImport(Darwin)
import Darwin
import os
#endif

@MainActor
public protocol HistoryMemorySyncStore: AnyObject {
    var memoryLibraryForSync: HistoryMemoryLibrary { get }
    func prepareMemoryForCloudSync() async throws
    func replaceMemoryFromCloudSync(_ library: HistoryMemoryLibrary) async throws
    func prepareMemoryForSync() throws
    func replaceMemoryForSync(_ library: HistoryMemoryLibrary) throws
}

public extension HistoryMemorySyncStore {
    func prepareMemoryForSync() throws {}
    func prepareMemoryForCloudSync() async throws { try prepareMemoryForSync() }
    func replaceMemoryFromCloudSync(_ library: HistoryMemoryLibrary) async throws { try replaceMemoryForSync(library) }
}

public extension Notification.Name {
    static let yankMemoryLibraryChanged = Notification.Name("yankMemoryLibraryChanged")
}

private func memoryMutationTime(_ now: Date, after previous: Date) -> Date {
    let millisecondsPerSecond: TimeInterval = 1_000
    let previousMilliseconds = (previous.timeIntervalSince1970 * millisecondsPerSecond).rounded()
    let next = Date(timeIntervalSince1970: (previousMilliseconds + 1) / millisecondsPerSecond)
    return max(now, next)
}

private func memoryFold(_ value: String) -> String {
    value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
}

public struct HistoryMemoryRecord: Equatable, Codable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case item
        case forgetClip
        case forgetApp
        case forgetRange
    }

    public enum Origin: String, Codable, Sendable {
        case selectionAction
        case translation
        case writingHelper
        case grabText

        public var label: String {
            switch self {
            case .selectionAction: "Selection"
            case .translation: "Translation"
            case .writingHelper: "Writing"
            case .grabText: "Grab Text"
            }
        }

        public var symbol: String {
            switch self {
            case .selectionAction: "text.cursor"
            case .translation: "translate"
            case .writingHelper: "text.badge.checkmark"
            case .grabText: "text.viewfinder"
            }
        }
    }

    public let id: UUID
    public let kind: Kind
    public private(set) var createdAt: Date
    public private(set) var origin: Origin?
    public private(set) var text: String?
    public private(set) var sourceApp: String?
    public private(set) var sourceBundleID: String?
    public private(set) var rangeStart: Date?
    public private(set) var rangeEnd: Date?
    public private(set) var forgotten: LauncherField<Bool>

    public var isForgotten: Bool { forgotten.value }

    public var previewLine: String {
        guard let text else { return "Text" }
        let first = text.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }
        return first.map(String.init) ?? "Text"
    }

    public init(
        id: UUID,
        kind: Kind,
        createdAt: Date,
        origin: Origin? = nil,
        text: String? = nil,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        rangeStart: Date? = nil,
        rangeEnd: Date? = nil,
        forgotten: LauncherField<Bool>
    ) {
        self.id = id
        self.kind = kind
        self.createdAt = createdAt
        if kind == .item && forgotten.value {
            self.origin = nil
            self.text = nil
            self.sourceApp = nil
            self.sourceBundleID = nil
        } else {
            self.origin = origin
            self.text = text
            self.sourceApp = sourceApp
            self.sourceBundleID = sourceBundleID
        }
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.forgotten = forgotten
    }

    public static func item(
        id: UUID = UUID(),
        origin: Origin,
        text: String,
        sourceApp: String?,
        sourceBundleID: String?,
        now: Date
    ) -> Self {
        Self(
            id: id,
            kind: .item,
            createdAt: now,
            origin: origin,
            text: text,
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID,
            forgotten: .init(value: false, changedAt: now)
        )
    }

    public static func forgetClip(clipID: UUID, now: Date) -> Self {
        Self(
            id: clipID,
            kind: .forgetClip,
            createdAt: now,
            forgotten: .init(value: true, changedAt: now)
        )
    }

    public static func forgetApp(
        id: UUID = UUID(),
        appName: String,
        bundleID: String?,
        until: Date
    ) -> Self {
        Self(
            id: id,
            kind: .forgetApp,
            createdAt: until,
            sourceApp: appName,
            sourceBundleID: bundleID,
            rangeEnd: until,
            forgotten: .init(value: true, changedAt: until)
        )
    }

    public static func forgetRange(
        id: UUID = UUID(),
        from start: Date,
        to end: Date,
        now: Date
    ) -> Self {
        let lower = min(start, end)
        let upper = max(start, end)
        return Self(
            id: id,
            kind: .forgetRange,
            createdAt: now,
            rangeStart: lower,
            rangeEnd: upper,
            forgotten: .init(value: true, changedAt: now)
        )
    }

    mutating func setForgotten(_ value: Bool, now: Date) {
        let changedAt = memoryMutationTime(now, after: forgotten.changedAt)
        forgotten = .init(value: value, changedAt: changedAt)
        if kind == .item && value {
            origin = nil
            text = nil
            sourceApp = nil
            sourceBundleID = nil
        }
    }

    mutating func restoreItem(_ snapshot: Self, now: Date) {
        guard kind == .item, snapshot.kind == .item else { return }
        let changedAt = memoryMutationTime(now, after: forgotten.changedAt)
        origin = snapshot.origin
        text = snapshot.text
        sourceApp = snapshot.sourceApp
        sourceBundleID = snapshot.sourceBundleID
        forgotten = .init(value: false, changedAt: changedAt)
    }

    public static func reconcile(_ a: Self, _ b: Self) -> Self {
        precondition(a.id == b.id)
        let forgotten = LauncherField.reconcile(a.forgotten, b.forgotten, orderedBy: launcherDeletionPrecedes)
        var merged = forgotten == a.forgotten ? a : b
        merged.createdAt = min(a.createdAt, b.createdAt)
        if merged.kind == .item && merged.forgotten.value {
            merged.origin = nil
            merged.text = nil
            merged.sourceApp = nil
            merged.sourceBundleID = nil
        }
        return merged
    }

    public func matchesApp(
        name: String?,
        bundleID: String?,
        resolvedNames: (String) -> Set<String>
    ) -> Bool {
        guard kind == .forgetApp, forgotten.value else { return false }
        if let ruleBundle = sourceBundleID, !ruleBundle.isEmpty {
            if let bundleID, !bundleID.isEmpty, ruleBundle.caseInsensitiveCompare(bundleID) == .orderedSame {
                return true
            }
            if let name, !name.isEmpty {
                let folded = memoryFold(name)
                if ruleBundle.caseInsensitiveCompare(name) == .orderedSame { return true }
                if resolvedNames(ruleBundle).contains(folded) { return true }
            }
        }
        if let ruleApp = sourceApp, !ruleApp.isEmpty {
            let foldedRule = memoryFold(ruleApp)
            if let name, !name.isEmpty, memoryFold(name) == foldedRule { return true }
            if let bundleID, !bundleID.isEmpty, resolvedNames(bundleID).contains(foldedRule) { return true }
        }
        return false
    }
}

public struct HistoryMemoryLibrary: Equatable, Codable, Sendable {
    public struct UndoToken: Equatable, Sendable {
        public let recordID: UUID
        public let kind: HistoryMemoryRecord.Kind
        public let snapshot: HistoryMemoryRecord?
        public let changedAt: Date
    }

    public struct BulkUndoToken: Equatable, Sendable {
        public let ruleID: UUID
        public let ruleChangedAt: Date
        public let forgottenItems: [(snapshot: HistoryMemoryRecord, changedAt: Date)]

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.ruleID == rhs.ruleID
                && lhs.ruleChangedAt == rhs.ruleChangedAt
                && lhs.forgottenItems.count == rhs.forgottenItems.count
                && zip(lhs.forgottenItems, rhs.forgottenItems).allSatisfy {
                    $0.snapshot == $1.snapshot && $0.changedAt == $1.changedAt
                }
        }
    }

    private static let fileVersion = 1

    public private(set) var allRecords: [HistoryMemoryRecord]

    private enum CodingKeys: String, CodingKey {
        case version
        case records
    }

    public init(
        allRecords: [HistoryMemoryRecord] = [],
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) {
        self.allRecords = Dictionary(
            allRecords.map { ($0.id, $0) },
            uniquingKeysWith: HistoryMemoryRecord.reconcile
        ).values.sorted { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        applyActiveForgetRules(resolvedAppNames: resolvedAppNames)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.fileVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Unsupported history memory library version."
            )
        }
        self.init(allRecords: try container.decode([HistoryMemoryRecord].self, forKey: .records))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.fileVersion, forKey: .version)
        try container.encode(allRecords, forKey: .records)
    }

    public static func reconcile(
        _ a: Self,
        _ b: Self,
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) -> Self {
        Self(allRecords: a.allRecords + b.allRecords, resolvedAppNames: resolvedAppNames)
    }

    private static func createdFirst(_ a: Date, _ aID: UUID, _ b: Date, _ bID: UUID) -> Bool {
        a != b ? a < b : aID.uuidString < bID.uuidString
    }

    public func record(id: UUID) -> HistoryMemoryRecord? {
        allRecords.first { $0.id == id }
    }

    public func activeItems(resolvedAppNames: (String) -> Set<String> = { _ in [] }) -> [HistoryMemoryRecord] {
        allRecords.filter { record in
            record.kind == .item && !record.isForgotten && record.text != nil
                && !isItemForgottenByRule(record, resolvedAppNames: resolvedAppNames)
        }
    }

    public func isClipForgotten(
        id: UUID,
        sourceApp: String?,
        timestamp: Date,
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) -> Bool {
        for record in allRecords {
            switch record.kind {
            case .forgetClip, .item:
                if record.id == id && record.isForgotten { return true }
            case .forgetApp:
                guard record.isForgotten else { continue }
                let until = record.rangeEnd ?? record.createdAt
                if timestamp <= until,
                   record.matchesApp(name: sourceApp, bundleID: nil, resolvedNames: resolvedAppNames) {
                    return true
                }
            case .forgetRange:
                guard record.isForgotten, let start = record.rangeStart, let end = record.rangeEnd else { continue }
                if timestamp >= start && timestamp <= end { return true }
            }
        }
        return false
    }

    public func isItemForgottenByRule(
        _ item: HistoryMemoryRecord,
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) -> Bool {
        latestMatchingForgetRuleTime(for: item, resolvedAppNames: resolvedAppNames) != nil
    }

    @discardableResult
    public mutating func applyActiveForgetRules(
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) -> Bool {
        var changed = false
        for index in allRecords.indices {
            let item = allRecords[index]
            guard item.kind == .item, !item.isForgotten,
                  let ruleTime = latestMatchingForgetRuleTime(for: item, resolvedAppNames: resolvedAppNames) else {
                continue
            }
            allRecords[index].setForgotten(true, now: ruleTime)
            changed = true
        }
        return changed
    }

    private func latestMatchingForgetRuleTime(
        for item: HistoryMemoryRecord,
        resolvedAppNames: (String) -> Set<String>
    ) -> Date? {
        guard item.kind == .item else { return nil }
        var latest: Date?
        for record in allRecords {
            guard record.isForgotten else { continue }
            let matches: Bool
            switch record.kind {
            case .forgetApp:
                let until = record.rangeEnd ?? record.createdAt
                matches = item.createdAt <= until
                    && record.matchesApp(
                        name: item.sourceApp, bundleID: item.sourceBundleID, resolvedNames: resolvedAppNames
                    )
            case .forgetRange:
                if let start = record.rangeStart, let end = record.rangeEnd {
                    matches = item.createdAt >= start && item.createdAt <= end
                } else {
                    matches = false
                }
            case .item, .forgetClip:
                matches = false
            }
            if matches {
                latest = latest.map { max($0, record.forgotten.changedAt) } ?? record.forgotten.changedAt
            }
        }
        return latest
    }

    public mutating func addItem(
        _ record: HistoryMemoryRecord,
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) {
        guard record.kind == .item else { return }
        var candidate = record
        if !candidate.isForgotten,
           let ruleTime = latestMatchingForgetRuleTime(for: candidate, resolvedAppNames: resolvedAppNames) {
            candidate.setForgotten(true, now: ruleTime)
        }
        if let index = allRecords.firstIndex(where: { $0.id == candidate.id }) {
            allRecords[index] = HistoryMemoryRecord.reconcile(allRecords[index], candidate)
        } else {
            allRecords.append(candidate)
            allRecords.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        }
    }

    @discardableResult
    public mutating func forgetClip(id: UUID, now: Date) -> UndoToken {
        if let index = allRecords.firstIndex(where: { $0.id == id }) {
            let snapshot = allRecords[index]
            allRecords[index].setForgotten(true, now: now)
            return UndoToken(
                recordID: id,
                kind: snapshot.kind,
                snapshot: snapshot,
                changedAt: allRecords[index].forgotten.changedAt
            )
        }
        let record = HistoryMemoryRecord.forgetClip(clipID: id, now: now)
        allRecords.append(record)
        allRecords.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        return UndoToken(recordID: id, kind: .forgetClip, snapshot: nil, changedAt: record.forgotten.changedAt)
    }

    public mutating func forgetItem(id: UUID, now: Date) -> UndoToken? {
        guard let index = allRecords.firstIndex(where: { $0.id == id && $0.kind == .item && !$0.isForgotten }) else {
            return nil
        }
        let snapshot = allRecords[index]
        allRecords[index].setForgotten(true, now: now)
        return UndoToken(
            recordID: id,
            kind: .item,
            snapshot: snapshot,
            changedAt: allRecords[index].forgotten.changedAt
        )
    }

    public mutating func forgetApp(
        name: String,
        bundleID: String?,
        until now: Date,
        resolvedAppNames: (String) -> Set<String> = { _ in [] }
    ) -> BulkUndoToken {
        let rule = HistoryMemoryRecord.forgetApp(appName: name, bundleID: bundleID, until: now)
        var wiped: [(snapshot: HistoryMemoryRecord, changedAt: Date)] = []
        for index in allRecords.indices {
            let item = allRecords[index]
            guard item.kind == .item, !item.isForgotten, item.createdAt <= now,
                  rule.matchesApp(name: item.sourceApp, bundleID: item.sourceBundleID, resolvedNames: resolvedAppNames)
            else { continue }
            allRecords[index].setForgotten(true, now: now)
            wiped.append((snapshot: item, changedAt: allRecords[index].forgotten.changedAt))
        }
        allRecords.append(rule)
        allRecords.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        return BulkUndoToken(ruleID: rule.id, ruleChangedAt: rule.forgotten.changedAt, forgottenItems: wiped)
    }

    public mutating func forgetRange(from start: Date, to end: Date, now: Date) -> BulkUndoToken {
        let lower = min(start, end)
        let upper = max(start, end)
        let rule = HistoryMemoryRecord.forgetRange(from: lower, to: upper, now: now)
        var wiped: [(snapshot: HistoryMemoryRecord, changedAt: Date)] = []
        for index in allRecords.indices {
            let item = allRecords[index]
            guard item.kind == .item, !item.isForgotten,
                  item.createdAt >= lower && item.createdAt <= upper else { continue }
            allRecords[index].setForgotten(true, now: now)
            wiped.append((snapshot: item, changedAt: allRecords[index].forgotten.changedAt))
        }
        allRecords.append(rule)
        allRecords.sort { Self.createdFirst($0.createdAt, $0.id, $1.createdAt, $1.id) }
        return BulkUndoToken(ruleID: rule.id, ruleChangedAt: rule.forgotten.changedAt, forgottenItems: wiped)
    }

    @discardableResult
    public mutating func undo(_ token: UndoToken, now: Date) -> Bool {
        guard let index = allRecords.firstIndex(where: {
            $0.id == token.recordID && $0.isForgotten && $0.forgotten.changedAt == token.changedAt
        }) else { return false }
        if allRecords[index].kind == .item, let snapshot = token.snapshot {
            allRecords[index].restoreItem(snapshot, now: now)
        } else {
            allRecords[index].setForgotten(false, now: now)
        }
        return true
    }

    @discardableResult
    public mutating func undo(_ token: BulkUndoToken, now: Date) -> Bool {
        guard let ruleIndex = allRecords.firstIndex(where: {
            $0.id == token.ruleID && $0.isForgotten && $0.forgotten.changedAt == token.ruleChangedAt
        }) else { return false }
        allRecords[ruleIndex].setForgotten(false, now: now)
        for entry in token.forgottenItems {
            guard let itemIndex = allRecords.firstIndex(where: {
                $0.id == entry.snapshot.id && $0.isForgotten && $0.forgotten.changedAt == entry.changedAt
            }) else { continue }
            allRecords[itemIndex].restoreItem(entry.snapshot, now: now)
        }
        return true
    }

    @discardableResult
    public mutating func enforceRetention(minutes: Int, now: Date) -> Bool {
        guard minutes > 0 else { return false }
        let cutoff = now.addingTimeInterval(-Double(minutes) * 60)
        var changed = false
        for index in allRecords.indices {
            let item = allRecords[index]
            guard item.kind == .item, !item.isForgotten, item.createdAt < cutoff else { continue }
            let expiryTime = item.createdAt.addingTimeInterval(ClipboardMerge.mergeBumpInterval)
            allRecords[index].setForgotten(true, now: expiryTime)
            changed = true
        }
        return changed
    }
}

public struct HistoryMemoryFile: Sendable {
    #if canImport(Darwin)
    private static let directoryMode = 0o700
    private static let fileMode = 0o600
    #if os(iOS)
    private static let protection: FileProtectionType = .completeUntilFirstUserAuthentication
    #else
    private static let protection: FileProtectionType = .complete
    #endif
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "app")
    #endif

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var file: URL { directory.appendingPathComponent("records.json") }

    public func load() throws -> HistoryMemoryLibrary {
        try loadIfPresent() ?? HistoryMemoryLibrary()
    }

    public func loadIfPresent() throws -> HistoryMemoryLibrary? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let data = try Data(contentsOf: file)
        let library = try JSONDecoder().decode(HistoryMemoryLibrary.self, from: data)
        struct RawFile: Decodable { let records: [HistoryMemoryRecord] }
        if let raw = try? JSONDecoder().decode(RawFile.self, from: data),
           raw.records != library.allRecords {
            try save(library)
            return library
        }
        #if canImport(Darwin)
        try prepareDirectory()
        try PrivateFileAttributes.apply(to: file, permissions: Self.fileMode, protection: Self.protection)
        #endif
        return library
    }

    public func save(_ library: HistoryMemoryLibrary) throws {
        #if os(Windows)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(library).write(to: file, options: .atomic)
        #else
        try prepareDirectory()
        let staged = directory.appendingPathComponent(".\(UUID().uuidString)")
        do {
            try JSONEncoder().encode(library).write(to: staged, options: .withoutOverwriting)
            try PrivateFileAttributes.apply(to: staged, permissions: Self.fileMode, protection: Self.protection)
            guard rename(staged.path, file.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            do {
                try FileManager.default.removeItem(at: staged)
            } catch let cleanupError as CocoaError where cleanupError.code == .fileNoSuchFile {
                throw error
            } catch {
                Self.log.warning("Could not remove a history memory staging file.")
            }
            throw error
        }
        #endif
    }

    #if canImport(Darwin)
    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.directoryMode]
        )
        try PrivateFileAttributes.apply(to: directory, permissions: Self.directoryMode, protection: Self.protection)
        var privateDirectory = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(attributes)
    }
    #endif
}
