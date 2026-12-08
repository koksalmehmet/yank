// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CryptoKit
import Foundation
import NaturalLanguage
import Observation

enum HistoryQuestion {
    private static let stems: Set<String> = ["what", "when", "where", "which", "who", "how", "find"]

    static func text(in query: String, aiEnabled: Bool) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "?" {
            guard !aiEnabled else { return nil }
            let rest = trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? nil : rest
        }
        guard trimmed.hasSuffix("?") || opensAsQuestion(trimmed) else { return nil }
        return trimmed
    }

    private static func opensAsQuestion(_ text: String) -> Bool {
        let first = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let stem = first.prefix(while: \.isLetter).lowercased()
        if stems.contains(stem) { return true }
        guard stem == "the" else { return false }
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return folded.contains("i copied")
    }
}

enum HistoryMemorySource: Equatable, Identifiable {
    case clip(ClipboardItem)
    case memory(HistoryMemoryRecord)

    var id: UUID {
        switch self {
        case let .clip(clip): clip.id
        case let .memory(record): record.id
        }
    }

    var timestamp: Date {
        switch self {
        case let .clip(clip): clip.timestamp
        case let .memory(record): record.createdAt
        }
    }

    var sourceApp: String? {
        switch self {
        case let .clip(clip): clip.sourceApp
        case let .memory(record): record.sourceApp
        }
    }
}

@MainActor
@Observable
final class HistoryMemory: HistoryMemorySyncStore {
    struct RememberedApp: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let bundleID: String?
        let count: Int
        let latestTimestamp: Date
    }

    static let provider = "history"
    static let questionID = LauncherCommand.ID(provider: provider, name: "question")
    static let answerID = LauncherCommand.ID(provider: provider, name: "answer")
    static let sourceCount = 5
    static let keywordLength = 4

    private static let coalesce: Duration = .milliseconds(150)
    private static let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    @ObservationIgnored private let index: HistoryMemoryIndex?
    @ObservationIgnored private let file: HistoryMemoryFile?
    @ObservationIgnored private var store: ClipboardStore?
    @ObservationIgnored private var settings: SettingsManager?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var exclusions: LauncherClipExclusions?
    @ObservationIgnored private var resolvedBundleNames: [String: Set<String>] = [:]
    @ObservationIgnored private var ticket = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var library = HistoryMemoryLibrary()
    private(set) var revision = 0

    init(directory: URL? = nil) {
        let target: URL?
        if let directory {
            target = directory
        } else if let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            target = base
                .appendingPathComponent("Yank", isDirectory: true)
                .appendingPathComponent("Memory", isDirectory: true)
        } else {
            target = nil
        }
        guard let target else {
            index = nil
            file = nil
            Log.app.warning("Could not find Application Support for history memory.")
            return
        }
        index = HistoryMemoryIndex(directory: target)
        let memoryFile = HistoryMemoryFile(directory: target)
        file = memoryFile
        do {
            var loaded = try memoryFile.load()
            if loaded.applyActiveForgetRules(resolvedAppNames: { self.appNames(for: $0) }) {
                try memoryFile.save(loaded)
            }
            library = loaded
        } catch {
            Log.app.warning("Could not read history memory records: \(error.localizedDescription, privacy: .public)")
        }
    }

    var memoryLibraryForSync: HistoryMemoryLibrary { library }

    func prepareMemoryForSync() throws {
        guard let file else { return }
        var merged: HistoryMemoryLibrary
        if let onDisk = try file.loadIfPresent() {
            merged = HistoryMemoryLibrary.reconcile(
                library, onDisk, resolvedAppNames: { self.appNames(for: $0) }
            )
        } else {
            merged = library
            merged.applyActiveForgetRules(resolvedAppNames: { self.appNames(for: $0) })
        }
        if merged != library {
            try file.save(merged)
            library = merged
            revision &+= 1
        }
    }

    func replaceMemoryForSync(_ next: HistoryMemoryLibrary) throws {
        var normalized = next
        normalized.applyActiveForgetRules(resolvedAppNames: { self.appNames(for: $0) })
        guard normalized != library else { return }
        try file?.save(normalized)
        library = normalized
        revision &+= 1
        noteChange()
        NotificationCenter.default.post(name: .yankHistoryMemoryChanged, object: nil)
    }

    func start(store: ClipboardStore, settings: SettingsManager) {
        guard observers.isEmpty else { return }
        self.store = store
        self.settings = settings
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .yankLocalStoreDidChange, object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteChange() }
        })
        observers.append(center.addObserver(forName: .yankReconciledStoreDidChange, object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteChange() }
        })
        observers.append(center.addObserver(forName: .yankCaptureSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteChange() }
        })
        observers.append(center.addObserver(forName: .yankHistoryMemoryChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteChange() }
        })
        noteChange()
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    @discardableResult
    func remember(
        text: String,
        origin: HistoryMemoryRecord.Origin,
        sourceApp: String?,
        sourceBundleID: String?,
        id: UUID = UUID(),
        now: Date = .now
    ) -> HistoryMemoryRecord? {
        guard let settings, settings.askYourHistory, settings.rememberWorkedOnText else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = currentExclusions(settings)
        guard allowed.allowsMemory(appName: sourceApp, bundleID: sourceBundleID) else { return nil }
        if ContentClassifier.isOneTimeCode(trimmed, sourceBundleID: sourceBundleID) { return nil }
        if ContentClassifier.isOneTimeCode(trimmed, sourceApp: sourceApp) { return nil }
        let record = HistoryMemoryRecord.item(
            id: id,
            origin: origin,
            text: text,
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID,
            now: now
        )
        var next = library
        next.addItem(record, resolvedAppNames: { self.appNames(for: $0) })
        guard next.record(id: record.id)?.isForgotten == false else { return nil }
        guard persistLocalChange(next) else { return nil }
        return record
    }

    func forget(source: HistoryMemorySource, now: Date = .now) -> HistoryMemoryLibrary.UndoToken? {
        var next = library
        let token: HistoryMemoryLibrary.UndoToken?
        switch source {
        case let .clip(clip):
            token = next.forgetClip(id: clip.id, now: now)
        case let .memory(record):
            token = next.forgetItem(id: record.id, now: now)
        }
        guard let token, persistLocalChange(next) else { return nil }
        return token
    }

    func forgetApp(name: String, bundleID: String? = nil, now: Date = .now) -> HistoryMemoryLibrary.BulkUndoToken? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var next = library
        let token = next.forgetApp(
            name: trimmed,
            bundleID: bundleID,
            until: now,
            resolvedAppNames: { self.appNames(for: $0) }
        )
        guard persistLocalChange(next) else { return nil }
        return token
    }

    func forgetRange(from start: Date, to end: Date, now: Date = .now) -> HistoryMemoryLibrary.BulkUndoToken? {
        var next = library
        let token = next.forgetRange(from: start, to: end, now: now)
        guard persistLocalChange(next) else { return nil }
        return token
    }

    @discardableResult
    func undo(_ token: HistoryMemoryLibrary.UndoToken, now: Date = .now) -> Bool {
        var next = library
        guard next.undo(token, now: now) else { return false }
        return persistLocalChange(next)
    }

    @discardableResult
    func undo(_ token: HistoryMemoryLibrary.BulkUndoToken, now: Date = .now) -> Bool {
        var next = library
        guard next.undo(token, now: now) else { return false }
        return persistLocalChange(next)
    }

    func isClipEligible(_ clip: ClipboardItem, settings: SettingsManager) -> Bool {
        let allowed = currentExclusions(settings)
        return isClipEligible(clip, allowed: allowed)
    }

    func isMemoryItemEligible(_ item: HistoryMemoryRecord, settings: SettingsManager) -> Bool {
        let allowed = currentExclusions(settings)
        return isMemoryItemEligible(item, allowed: allowed)
    }

    func rememberedApps(in store: ClipboardStore) -> [RememberedApp] {
        _ = revision
        guard let settings else { return [] }
        let allowed = currentExclusions(settings)
        let pending = Set(store.pendingDeletion?.items.map(\.id) ?? [])
        var grouped: [String: (name: String, bundleID: String?, count: Int, latest: Date)] = [:]
        var seenIDs = Set<UUID>()

        for clip in store.items where !pending.contains(clip.id) && isClipEligible(clip, allowed: allowed) {
            seenIDs.insert(clip.id)
            guard let name = clip.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                continue
            }
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if var existing = grouped[key] {
                existing.count += 1
                if clip.timestamp > existing.latest { existing.latest = clip.timestamp }
                grouped[key] = existing
            } else {
                grouped[key] = (name: name, bundleID: nil, count: 1, latest: clip.timestamp)
            }
        }

        let deletedClipIDs = Set(store.items.filter(\.isDeleted).map(\.id))
        for item in library.activeItems(resolvedAppNames: { self.appNames(for: $0) }) {
            guard !seenIDs.contains(item.id), !deletedClipIDs.contains(item.id),
                  isMemoryItemEligible(item, allowed: allowed) else { continue }
            guard let name = item.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                continue
            }
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if var existing = grouped[key] {
                existing.count += 1
                if existing.bundleID == nil { existing.bundleID = item.sourceBundleID }
                if item.createdAt > existing.latest { existing.latest = item.createdAt }
                grouped[key] = existing
            } else {
                grouped[key] = (name: name, bundleID: item.sourceBundleID, count: 1, latest: item.createdAt)
            }
        }

        return grouped.map { key, value in
            RememberedApp(
                id: key,
                name: value.name,
                bundleID: value.bundleID,
                count: value.count,
                latestTimestamp: value.latest
            )
        }.sorted { lhs, rhs in
            if lhs.latestTimestamp != rhs.latestTimestamp { return lhs.latestTimestamp > rhs.latestTimestamp }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// The candidate whose text is closest in meaning to `text`, when it is at least `minimum` alike. Nothing is
    /// stored: the candidates' vectors are kept in memory while Yank runs.
    func closest(to text: String, among candidates: [RelatedCandidate], minimum: Float) async -> RelatedCandidate? {
        guard let index else { return nil }
        let found = await index.closest(to: text, among: candidates, minimum: minimum)
        return candidates.first { $0.id == found }
    }

    func closestSources(to question: String, in store: ClipboardStore) async -> [HistoryMemorySource] {
        guard let settings, settings.askYourHistory else { return [] }
        let scores = await index?.scores(for: question) ?? [:]
        let allowed = currentExclusions(settings)
        let pending = Set(store.pendingDeletion?.items.map(\.id) ?? [])
        var byID: [UUID: HistoryMemorySource] = [:]
        var deletedClipIDs = Set<UUID>()
        for clip in store.items {
            if clip.isDeleted {
                deletedClipIDs.insert(clip.id)
                continue
            }
            guard !pending.contains(clip.id), isClipEligible(clip, allowed: allowed) else { continue }
            byID[clip.id] = .clip(clip)
        }
        for item in library.activeItems(resolvedAppNames: { self.appNames(for: $0) }) {
            guard byID[item.id] == nil, !deletedClipIDs.contains(item.id), !pending.contains(item.id),
                  isMemoryItemEligible(item, allowed: allowed) else { continue }
            byID[item.id] = .memory(item)
        }

        let words = Set(question.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= Self.keywordLength })
        var keywordCounts: [UUID: Int] = [:]
        for word in words {
            for clip in store.filteredItems(search: word, activeTag: nil) where byID[clip.id] != nil {
                keywordCounts[clip.id, default: 0] += 1
            }
            for (id, source) in byID {
                guard case let .memory(record) = source else { continue }
                let matchesText = record.text?.localizedStandardContains(word) == true
                let matchesApp = record.sourceApp?.localizedStandardContains(word) == true
                if matchesText || matchesApp {
                    keywordCounts[id, default: 0] += 1
                }
            }
        }

        let candidates = keywordCounts.isEmpty ? Array(byID.values) : keywordCounts.keys.compactMap { byID[$0] }
        let ranked = candidates.compactMap { source -> (source: HistoryMemorySource, score: Float, keywords: Int)? in
            let score = scores[source.id] ?? 0
            let count = keywordCounts[source.id] ?? 0
            return score > 0 || count > 0 ? (source, score, count) : nil
        }.sorted { lhs, rhs in
            if lhs.keywords != rhs.keywords { return lhs.keywords > rhs.keywords }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.source.timestamp > rhs.source.timestamp
        }

        let cut = Array(ranked.prefix(Self.sourceCount))
        return cut.sorted { lhs, rhs in
            if lhs.source.timestamp != rhs.source.timestamp { return lhs.source.timestamp > rhs.source.timestamp }
            if lhs.keywords != rhs.keywords { return lhs.keywords > rhs.keywords }
            return lhs.score > rhs.score
        }.map(\.source)
    }

    private func persistLocalChange(_ next: HistoryMemoryLibrary) -> Bool {
        do {
            try file?.save(next)
            library = next
            revision &+= 1
            noteChange()
            NotificationCenter.default.post(name: .yankMemoryLibraryChanged, object: self)
            return true
        } catch {
            Log.app.warning("Could not save history memory records: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func isClipEligible(_ clip: ClipboardItem, allowed: LauncherClipExclusions) -> Bool {
        guard clip.expiration == nil, !clip.isDeleted, allowed.allowsSource(of: clip) else { return false }
        return !library.isClipForgotten(
            id: clip.id,
            sourceApp: clip.sourceApp,
            timestamp: clip.timestamp,
            resolvedAppNames: { self.appNames(for: $0) }
        )
    }

    private func isMemoryItemEligible(_ item: HistoryMemoryRecord, allowed: LauncherClipExclusions) -> Bool {
        guard item.kind == .item, !item.isForgotten, let text = item.text, !text.allSatisfy(\.isWhitespace),
              allowed.allowsMemory(appName: item.sourceApp, bundleID: item.sourceBundleID),
              !library.isItemForgottenByRule(item, resolvedAppNames: { self.appNames(for: $0) }) else {
            return false
        }
        if ContentClassifier.isOneTimeCode(text, sourceBundleID: item.sourceBundleID) { return false }
        if ContentClassifier.isOneTimeCode(text, sourceApp: item.sourceApp) { return false }
        return true
    }

    private func appNames(for bundleID: String) -> Set<String> {
        if let cached = resolvedBundleNames[bundleID] { return cached }
        let names = LauncherClipExclusions.resolvedAppNames(for: bundleID)
        resolvedBundleNames[bundleID] = names
        return names
    }

    private func noteChange() {
        guard let settings else { return }
        let generation = bump()
        task?.cancel()
        guard settings.askYourHistory else {
            task = Task { [index] in
                guard !Task.isCancelled else { return }
                await index?.claim(generation)
                guard !Task.isCancelled else { return }
                await index?.discard(generation)
            }
            return
        }
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.coalesce)
            } catch {
                return
            }
            guard let self, self.ticket == generation else { return }
            await self.sync(generation)
        }
    }

    private func bump() -> Int {
        ticket += 1
        return ticket
    }

    private func sync(_ generation: Int) async {
        guard let store, let settings, settings.askYourHistory, ticket == generation, let index else { return }
        let retentionMinutes = settings.captureSettings.retentionMinutes
        if retentionMinutes > 0 {
            var retained = library
            if retained.enforceRetention(minutes: retentionMinutes, now: .now) {
                _ = persistLocalChange(retained)
                return
            }
        }
        await index.claim(generation)
        guard ticket == generation, !Task.isCancelled else { return }
        await index.open()
        guard ticket == generation, !Task.isCancelled else { return }
        let allowed = currentExclusions(settings)
        let eligibleClips = store.items.filter { isClipEligible($0, allowed: allowed) }
        let clipIDs = Set(eligibleClips.map(\.id))
        let deletedClipIDs = Set(store.items.filter(\.isDeleted).map(\.id))
        let eligibleItems = library.activeItems(resolvedAppNames: { self.appNames(for: $0) }).filter { item in
            !clipIDs.contains(item.id) && !deletedClipIDs.contains(item.id)
                && isMemoryItemEligible(item, allowed: allowed)
        }
        let known = await index.fingerprints()
        guard ticket == generation, !Task.isCancelled else { return }
        let eligibleIDs = clipIDs.union(eligibleItems.map(\.id))
        if await index.remove(Set(known.keys).subtracting(eligibleIDs), generation: generation) {
            await index.save(generation)
        }
        for clip in eligibleClips {
            guard ticket == generation, !Task.isCancelled else { return }
            let fingerprint = Self.fingerprint(of: clip)
            if known[clip.id] == fingerprint { continue }
            switch await indexedText(for: clip, store: store) {
            case .unavailable:
                guard ticket == generation, !Task.isCancelled else { return }
                await index.remove([clip.id], generation: generation)
            case .blank:
                guard ticket == generation, !Task.isCancelled else { return }
                await index.upsert(
                    id: clip.id, timestamp: clip.timestamp, fingerprint: fingerprint,
                    model: "", vector: [], generation: generation
                )
            case let .ready(text):
                guard let embedded = await index.embed(text) else {
                    guard ticket == generation, !Task.isCancelled else { return }
                    await index.remove([clip.id], generation: generation)
                    continue
                }
                guard ticket == generation, !Task.isCancelled else { return }
                await index.upsert(
                    id: clip.id, timestamp: clip.timestamp, fingerprint: fingerprint,
                    model: embedded.model, vector: embedded.vector, generation: generation
                )
            }
            await Task.yield()
        }
        for item in eligibleItems {
            guard ticket == generation, !Task.isCancelled else { return }
            let fingerprint = Self.fingerprint(of: item)
            if known[item.id] == fingerprint { continue }
            guard let text = item.text, !text.allSatisfy(\.isWhitespace) else {
                await index.upsert(
                    id: item.id, timestamp: item.createdAt, fingerprint: fingerprint,
                    model: "", vector: [], generation: generation
                )
                continue
            }
            let content = body(sourceApp: item.sourceApp, timestamp: item.createdAt, text: text)
            guard let embedded = await index.embed(content) else {
                guard ticket == generation, !Task.isCancelled else { return }
                await index.remove([item.id], generation: generation)
                continue
            }
            guard ticket == generation, !Task.isCancelled else { return }
            await index.upsert(
                id: item.id, timestamp: item.createdAt, fingerprint: fingerprint,
                model: embedded.model, vector: embedded.vector, generation: generation
            )
            await Task.yield()
        }
        guard ticket == generation, !Task.isCancelled else { return }
        await index.save(generation)
    }

    private func currentExclusions(_ settings: SettingsManager) -> LauncherClipExclusions {
        let bundleIDs = settings.excludedBundleIDs
        if exclusions?.bundleIDs != bundleIDs { exclusions = LauncherClipExclusions(bundleIDs) }
        return exclusions ?? LauncherClipExclusions(bundleIDs)
    }

    private enum IndexedText {
        case ready(String)
        case blank
        case unavailable
    }

    private func indexedText(for clip: ClipboardItem, store: ClipboardStore) async -> IndexedText {
        switch clip.type {
        case .image:
            guard let text = clip.recognizedText, !text.allSatisfy(\.isWhitespace) else { return .blank }
            return .ready(body(sourceApp: clip.sourceApp, timestamp: clip.timestamp, text: text))
        case .text:
            guard let text = await store.pasteAsTextContent(for: clip) else { return .unavailable }
            guard !text.allSatisfy(\.isWhitespace) else { return .blank }
            return .ready(body(sourceApp: clip.sourceApp, timestamp: clip.timestamp, text: text))
        }
    }

    private func body(sourceApp: String?, timestamp: Date, text: String) -> String {
        let app = sourceApp ?? ""
        return "\(app)\n\(Self.stamp.string(from: timestamp))\n\(text)"
    }

    private static func fingerprint(of clip: ClipboardItem) -> Data {
        let fields = [
            clip.type.rawValue,
            clip.sourceApp ?? "",
            String(clip.timestamp.timeIntervalSinceReferenceDate),
            clip.textContent ?? "",
            clip.textFilename ?? "",
            clip.recognizedText ?? "",
            clip.originalSizeBytes.map(String.init) ?? ""
        ]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8))
        return Data(digest)
    }

    private static func fingerprint(of item: HistoryMemoryRecord) -> Data {
        let fields = [
            "memory",
            item.origin?.rawValue ?? "",
            item.sourceApp ?? "",
            item.sourceBundleID ?? "",
            String(item.createdAt.timeIntervalSinceReferenceDate),
            item.text ?? ""
        ]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8))
        return Data(digest)
    }
}

/// A piece of text to compare a copy with. `stamp` changes when the text does.
struct RelatedCandidate: Sendable {
    let id: UUID
    let stamp: Int
    let text: String
}

private actor HistoryMemoryIndex {
    struct Embedded: Sendable {
        let model: String
        let vector: [Float]
    }

    private struct Record {
        var timestamp: TimeInterval
        var fingerprint: Data
        var model: String
        var vector: [Float]
    }

    private let directory: URL
    private let fileURL: URL
    private var records: [UUID: Record] = [:]
    private var generation = 0
    private var opened = false
    private var contextualByLanguage: [NLLanguage: NLContextualEmbedding] = [:]
    private var contextualByModel: [String: NLContextualEmbedding] = [:]
    private var contextualMisses: Set<NLLanguage> = []
    private var sentenceModels: [NLLanguage: NLEmbedding] = [:]

    init(directory: URL) {
        self.directory = directory
        fileURL = directory.appendingPathComponent("index")
    }

    func claim(_ generation: Int) {
        guard generation > self.generation else { return }
        self.generation = generation
    }

    func open() {
        guard !opened else { return }
        opened = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = Self.decode(data) else {
            records = [:]
            Log.app.warning("History memory could not be read and will be rebuilt.")
            return
        }
        records = decoded
    }

    func fingerprints() -> [UUID: Data] {
        records.mapValues(\.fingerprint)
    }

    @discardableResult
    func remove(_ ids: Set<UUID>, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        var removed = false
        for id in ids {
            if records.removeValue(forKey: id) != nil { removed = true }
        }
        return removed
    }

    func upsert(
        id: UUID, timestamp: Date, fingerprint: Data, model: String, vector: [Float], generation: Int
    ) {
        guard self.generation == generation else { return }
        records[id] = Record(
            timestamp: timestamp.timeIntervalSinceReferenceDate, fingerprint: fingerprint,
            model: model, vector: vector
        )
    }

    func discard(_ generation: Int) {
        guard self.generation == generation else { return }
        opened = true
        records = [:]
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            Log.app.warning("Could not delete history memory: \(error.localizedDescription, privacy: .public)")
        }
    }

    func save(_ generation: Int) {
        guard self.generation == generation else { return }
        guard let encoded = Self.encode(records) else {
            Log.app.warning("Could not save history memory.")
            return
        }
        do {
            try ensureDirectory()
            try Self.write(encoded, to: fileURL)
        } catch {
            Log.app.warning("Could not save history memory: \(error.localizedDescription, privacy: .public)")
        }
    }

    func embed(_ text: String) async -> Embedded? {
        guard !text.isEmpty, !Task.isCancelled else { return nil }
        let language = Self.language(of: text)
        if let embedding = await contextualModel(for: language),
           let vector = contextualVector(embedding, text: text, language: language) {
            return Embedded(model: embedding.modelIdentifier, vector: vector)
        }
        let sentenceLanguage = sentenceModel(for: language) != nil ? language : NLLanguage.english
        if let embedding = sentenceModel(for: sentenceLanguage),
           let vector = Self.sentenceVector(embedding, text: text) {
            return Embedded(model: "sentence:\(sentenceLanguage.rawValue)", vector: vector)
        }
        return nil
    }

    private var relatedVectors: [UUID: (stamp: Int, embedded: Embedded)] = [:]

    func closest(to text: String, among candidates: [RelatedCandidate], minimum: Float) async -> UUID? {
        guard let query = await embed(text) else { return nil }
        var best: (id: UUID, score: Float)?
        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            if relatedVectors[candidate.id]?.stamp != candidate.stamp {
                guard let embedded = await embed(candidate.text) else { continue }
                relatedVectors[candidate.id] = (candidate.stamp, embedded)
            }
            guard let known = relatedVectors[candidate.id]?.embedded, known.model == query.model,
                  let score = Self.dot(query.vector, known.vector), score >= minimum, score > (best?.score ?? 0)
            else { continue }
            best = (candidate.id, score)
        }
        relatedVectors = relatedVectors.filter { entry in candidates.contains { $0.id == entry.key } }
        return best?.id
    }

    func scores(for question: String) async -> [UUID: Float] {
        open()
        guard !records.isEmpty, !Task.isCancelled else { return [:] }
        var queries: [String: [Float]] = [:]
        for model in Set(records.values.map(\.model)) where !model.isEmpty {
            guard !Task.isCancelled else { return [:] }
            if model.hasPrefix("sentence:") {
                let language = NLLanguage(rawValue: String(model.dropFirst("sentence:".count)))
                if let embedding = sentenceModel(for: language),
                   let vector = Self.sentenceVector(embedding, text: question) {
                    queries[model] = vector
                }
            } else if let embedding = await contextualModel(identifier: model) {
                let detected = Self.language(of: question)
                let language = embedding.languages.contains(detected) ? detected : (embedding.languages.first ?? detected)
                if let vector = contextualVector(embedding, text: question, language: language) {
                    queries[model] = vector
                }
            }
        }
        var scores: [UUID: Float] = [:]
        for (id, record) in records {
            guard let query = queries[record.model], let score = Self.dot(query, record.vector) else { continue }
            scores[id] = score
        }
        return scores
    }

    private func contextualModel(for language: NLLanguage) async -> NLContextualEmbedding? {
        if let cached = contextualByLanguage[language] { return cached }
        if contextualMisses.contains(language) || Task.isCancelled { return nil }
        guard let embedding = NLContextualEmbedding(language: language) else {
            contextualMisses.insert(language)
            return nil
        }
        guard await prepare(embedding) else {
            if !Task.isCancelled { contextualMisses.insert(language) }
            return nil
        }
        contextualByLanguage[language] = embedding
        contextualByModel[embedding.modelIdentifier] = embedding
        return embedding
    }

    private func contextualModel(identifier: String) async -> NLContextualEmbedding? {
        if let cached = contextualByModel[identifier] { return cached }
        guard !Task.isCancelled, let embedding = NLContextualEmbedding(modelIdentifier: identifier) else { return nil }
        guard await prepare(embedding) else { return nil }
        contextualByModel[identifier] = embedding
        return embedding
    }

    private func prepare(_ embedding: NLContextualEmbedding) async -> Bool {
        do {
            if !embedding.hasAvailableAssets {
                let assets = try await embedding.requestAssets()
                guard assets == .available else { return false }
            }
            guard !Task.isCancelled else { return false }
            try embedding.load()
            return true
        } catch {
            return false
        }
    }

    private func contextualVector(
        _ embedding: NLContextualEmbedding, text: String, language: NLLanguage
    ) -> [Float]? {
        let limit = embedding.maximumSequenceLength
        var sum: [Double] = []
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            if Task.isCancelled { return nil }
            let end: String.Index
            if limit > 0 {
                end = text.index(index, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            } else {
                end = text.endIndex
            }
            let slice = String(text[index..<end])
            if slice.isEmpty { break }
            do {
                let result = try embedding.embeddingResult(for: slice, language: language)
                let range = result.string.startIndex..<result.string.endIndex
                result.enumerateTokenVectors(in: range) { (vector: [Double], _) -> Bool in
                    if sum.isEmpty { sum = Array(repeating: 0, count: vector.count) }
                    guard vector.count == sum.count else { return true }
                    for offset in vector.indices { sum[offset] += vector[offset] }
                    count += 1
                    return true
                }
            } catch {
                return nil
            }
            if end == index { return nil }
            index = end
            if limit <= 0 { break }
        }
        guard count > 0 else { return nil }
        return Self.normalize(sum.map { $0 / Double(count) })
    }

    private func sentenceModel(for language: NLLanguage) -> NLEmbedding? {
        if let cached = sentenceModels[language] { return cached }
        guard let model = NLEmbedding.sentenceEmbedding(for: language) else { return nil }
        sentenceModels[language] = model
        return model
    }

    private static func sentenceVector(_ embedding: NLEmbedding, text: String) -> [Float]? {
        if let vector = embedding.vector(for: text), let normalized = normalize(vector) { return normalized }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var sum: [Double] = []
        var count = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = String(text[range])
            if let vector = embedding.vector(for: sentence) {
                if sum.isEmpty { sum = Array(repeating: 0, count: vector.count) }
                if vector.count == sum.count {
                    for offset in vector.indices { sum[offset] += vector[offset] }
                    count += 1
                }
            }
            return true
        }
        guard count > 0 else { return nil }
        return normalize(sum.map { $0 / Double(count) })
    }

    private static func language(of text: String) -> NLLanguage {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage ?? .english
    }

    private static func normalize(_ vector: [Double]) -> [Float]? {
        let length = vector.reduce(0) { $0 + $1 * $1 }
        guard length > 0 else { return nil }
        let scale = 1 / length.squareRoot()
        return vector.map { Float($0 * scale) }
    }

    private static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float? {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return nil }
        var sum: Float = 0
        for offset in lhs.indices { sum += lhs[offset] * rhs[offset] }
        return sum
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try PrivateFileAttributes.apply(to: directory, permissions: 0o700, protection: .complete)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try PrivateFileAttributes.apply(to: url, permissions: 0o600, protection: .complete)
    }

    private static let magic = Data("YMEM".utf8)
    private static let version: UInt32 = 1

    private static func encode(_ records: [UUID: Record]) -> Data? {
        guard let count = UInt32(exactly: records.count) else { return nil }
        var data = Data()
        data.append(magic)
        append(version, to: &data)
        append(count, to: &data)
        for (id, record) in records {
            let model = Data(record.model.utf8)
            guard let fingerprintLength = UInt16(exactly: record.fingerprint.count),
                  let modelLength = UInt16(exactly: model.count),
                  let dimension = UInt32(exactly: record.vector.count) else { return nil }
            withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
            append(record.timestamp.bitPattern.littleEndian, to: &data)
            append(fingerprintLength, to: &data)
            data.append(record.fingerprint)
            append(modelLength, to: &data)
            data.append(model)
            append(dimension, to: &data)
            for value in record.vector {
                append(value.bitPattern.littleEndian, to: &data)
            }
        }
        return data
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func decode(_ data: Data) -> [UUID: Record]? {
        var cursor = Cursor(data: data)
        guard cursor.bytes(magic.count) == magic, cursor.integer(UInt32.self) == version,
              let count = cursor.integer(UInt32.self), let total = Int(exactly: count) else { return nil }
        var records: [UUID: Record] = [:]
        for _ in 0..<total {
            guard let id = cursor.uuid(), let bits = cursor.integer(UInt64.self),
                  let fingerprintLength = cursor.integer(UInt16.self),
                  let fingerprint = cursor.bytes(Int(fingerprintLength)),
                  let model = cursor.string(), let dimension = cursor.integer(UInt32.self),
                  let width = Int(exactly: dimension), width >= 0,
                  cursor.remaining / MemoryLayout<Float>.size >= width else { return nil }
            var vector: [Float] = []
            vector.reserveCapacity(width)
            for _ in 0..<width {
                guard let raw = cursor.integer(UInt32.self) else { return nil }
                vector.append(Float(bitPattern: raw))
            }
            records[id] = Record(
                timestamp: Double(bitPattern: bits), fingerprint: fingerprint, model: model, vector: vector
            )
        }
        guard cursor.remaining == 0 else { return nil }
        return records
    }

    private struct Cursor {
        let data: Data
        var offset = 0

        var remaining: Int { data.count - offset }

        mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, offset <= data.count, count <= data.count - offset else { return nil }
            let end = offset + count
            let slice = data.subdata(in: offset..<end)
            offset = end
            return slice
        }

        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            guard let raw = bytes(MemoryLayout<T>.size) else { return nil }
            var value = T.zero
            _ = withUnsafeMutableBytes(of: &value) { dest in
                raw.copyBytes(to: dest)
            }
            return T(littleEndian: value)
        }

        mutating func uuid() -> UUID? {
            guard let raw = bytes(MemoryLayout<uuid_t>.size) else { return nil }
            var bytes = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            _ = withUnsafeMutableBytes(of: &bytes) { dest in
                raw.copyBytes(to: dest)
            }
            return UUID(uuid: bytes)
        }

        mutating func string() -> String? {
            guard let length = integer(UInt16.self), let raw = bytes(Int(length)) else { return nil }
            return String(data: raw, encoding: .utf8)
        }
    }
}
