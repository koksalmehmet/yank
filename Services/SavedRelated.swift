// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

/// When you copy text close in meaning to a saved page or note, says so once, with a button to open it. The
/// match runs on this Mac with its own language models, and nothing about what was copied leaves it.
@MainActor
final class SavedRelated {
    private static let shownKey = "savedRelatedShown"
    private static let settleDelay: Duration = .seconds(2)
    /// Shorter copies (a word, a number, a link) are too little to match by meaning.
    private static let minimumCharacters = 60
    private static let maximumCharacters = 2_000
    /// How alike two texts must be, from 0 to 1, for one to count as related to the other.
    private static let minimumLikeness: Float = 0.72
    private static let newestCandidates = 200

    private let store: ClipboardStore
    private let library: SavedLibrary
    private let memory: HistoryMemory
    private let settings: SettingsManager
    private let open: @MainActor (SavedRecord) -> Void
    private let hud = YankActionHUD()
    private var observer: (any NSObjectProtocol)?
    private var task: Task<Void, Never>?

    init(store: ClipboardStore, library: SavedLibrary, memory: HistoryMemory, settings: SettingsManager,
         open: @escaping @MainActor (SavedRecord) -> Void) {
        self.store = store
        self.library = library
        self.memory = memory
        self.settings = settings
        self.open = open
        observer = NotificationCenter.default.addObserver(forName: .yankDidCapture, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.copied() }
        }
    }

    isolated deinit {
        task?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func copied() {
        task?.cancel()
        guard let clip = store.items.first, clip.type == .text, memory.isClipEligible(clip, settings: settings) else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: Self.settleDelay) } catch { return }
            await self?.look(for: clip)
        }
    }

    private func look(for clip: ClipboardItem) async {
        guard let text = await store.pasteAsTextContent(for: clip) else { return }
        let copied = String(text.prefix(Self.maximumCharacters))
        guard copied.count >= Self.minimumCharacters,
              !ContentClassifier.isOneTimeCode(copied, sourceApp: clip.sourceApp) else { return }
        var shown = Set(UserDefaults.standard.stringArray(forKey: Self.shownKey) ?? [])
        let records = library.store.records.filter {
            !$0.isDeleted && ($0.kind == .page || $0.kind == .note) && !shown.contains($0.id.uuidString)
        }.sorted { $0.createdAt > $1.createdAt }.prefix(Self.newestCandidates)
        let candidates = records.map { record in
            let body = record.kind == .note ? record.text : record.title + "\n" + (library.pageText(of: record) ?? "")
            let text = String(body.prefix(Self.maximumCharacters))
            return RelatedCandidate(id: record.id, stamp: text.hashValue, text: text)
        }.filter { !$0.text.allSatisfy(\.isWhitespace) }
        guard !Task.isCancelled,
              let match = await memory.closest(to: copied, among: candidates, minimum: Self.minimumLikeness),
              !Task.isCancelled, let record = records.first(where: { $0.id == match.id }) else { return }
        shown.insert(record.id.uuidString)
        UserDefaults.standard.set(Array(shown), forKey: Self.shownKey)
        let name = record.kind == .note ? record.name : record.title
        hud.show(.init(message: name.isEmpty ? "Related to something you saved" : "Related: \(name)",
                       action: .init(title: "Open", run: { [open] in open(record) })), on: nil)
    }
}
