// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation

struct ClipboardPanelSwipe {
    enum Action: Equatable {
        case delete, pin

        init?(offset: CGFloat) {
            guard offset != 0 else { return nil }
            self = offset < 0 ? .delete : .pin
        }

        var revealOffset: CGFloat {
            self == .delete ? -ClipboardPanelSwipe.revealWidth : ClipboardPanelSwipe.revealWidth
        }
    }

    enum End: Equatable {
        case close, reveal(Action), commit(Action)
    }

    private enum Axis { case undecided, horizontal, vertical }

    static let revealWidth: CGFloat = 84
    private static let revealThreshold: CGFloat = 38
    private static let commitThreshold: CGFloat = 148
    private static let maximumOffset: CGFloat = 168
    private static let axisThreshold: CGFloat = 8
    private static let horizontalRatio: CGFloat = 1.3

    private let initialOffset: CGFloat
    private var horizontalDistance: CGFloat = 0
    private var verticalDistance: CGFloat = 0
    private var axis = Axis.undecided

    init(initialOffset: CGFloat = 0) { self.initialOffset = initialOffset }

    var isHorizontal: Bool { axis == .horizontal }
    var isVertical: Bool { axis == .vertical }

    var offset: CGFloat {
        let proposed = initialOffset + horizontalDistance
        if initialOffset > 0 && proposed < 0 || initialOffset < 0 && proposed > 0 { return 0 }
        return min(max(proposed, -Self.maximumOffset), Self.maximumOffset)
    }

    mutating func advance(dx: CGFloat, dy: CGFloat) {
        guard !isVertical else { return }
        horizontalDistance += dx
        guard !isHorizontal else { return }
        verticalDistance += dy
        guard max(abs(horizontalDistance), abs(verticalDistance)) >= Self.axisThreshold else { return }
        axis = abs(horizontalDistance) >= abs(verticalDistance) * Self.horizontalRatio ? .horizontal : .vertical
    }

    func end() -> End {
        guard isHorizontal, let action = Action(offset: offset) else { return .close }
        if abs(offset) >= Self.commitThreshold { return .commit(action) }
        return abs(offset) >= Self.revealThreshold ? .reveal(action) : .close
    }
}

struct ClipboardPanelSwipeReveal: Equatable {
    let id: UUID
    let offset: CGFloat
    let isTracking: Bool
}

enum ClipboardPanelRow: Identifiable, Equatable {
    enum ID: Hashable {
        case snippet(UUID), value(String), clip(UUID)
    }

    case snippet(LauncherSnippet), value(CaretLauncherResults.Value), clip(ClipboardItem)

    var id: ID {
        switch self {
        case let .snippet(snippet): .snippet(snippet.id)
        case let .value(value): .value(value.title)
        case let .clip(clip): .clip(clip.id)
        }
    }

    var title: String {
        switch self {
        case let .snippet(snippet): snippet.name
        case let .value(value): value.title
        case let .clip(clip): clip.kind.isLink ? clip.kind.secondaryDetail(sourceApp: nil) ?? clip.excerpt : clip.excerpt
        }
    }

    var clip: ClipboardItem? {
        if case let .clip(item) = self { return item }
        return nil
    }
}

@MainActor
@Observable
final class ClipboardPanelModel {
    let store: ClipboardStore
    let settings: SettingsManager
    let smartSearch = ClipboardPanelSmartSearch()
    var caret: ClipboardCaretSession?
    var query = ""
    var tall = false
    var grid = false
    var showsPreview = false
    var paneHeight: CGFloat = ClipboardPanelLayout.compactHeight
    var focusRequest = 0
    private(set) var captureAtOpen: UUID?
    var selection = ClipSelectionState()
    var focusedSupplement: ClipboardPanelRow.ID?
    var editor: String?
    var editorClip: ClipboardItem?
    var rewriteResult: LauncherAIResult?
    var rewriteClipID: UUID?
    var rewriteHiddenCount = 0
    var rewriteMeter: LauncherTokenMeterInput?
    var isEditingTag = false
    var swipeReveal: ClipboardPanelSwipeReveal?
    private var exclusions: LauncherClipExclusions?

    init(store: ClipboardStore, settings: SettingsManager) {
        self.store = store
        self.settings = settings
    }

    var clips: [ClipboardItem] {
        let durable = store.filteredItems(search: smartSearch.results == nil ? query : "", activeTag: nil)
        let expiring = caret == nil && smartSearch.results == nil
            ? ClipQuery.filter(PendingDeletePolicy.visibleItems(store.expiringClips.map(\.item), pending: store.pendingDeletion),
                               search: query, activeTag: nil) : []
        let results = expiring.isEmpty ? durable : (durable + expiring).sorted {
            $0.isPinned != $1.isPinned ? $0.isPinned : $0.timestamp > $1.timestamp
        }
        if !grid, exclusions == nil, smartSearch.results == nil { return results }
        let smartIDs = smartSearch.results.map { Set($0.map(\.id)) }
        return results.filter { (clip: ClipboardItem) -> Bool in
            (!grid || clip.type == .image)
                && (smartIDs?.contains(clip.id) ?? true)
                && (exclusions?.allowsSource(of: clip) ?? true)
        }
    }

    var supplements: [ClipboardPanelRow] {
        guard let caret, !grid else { return [] }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let library = caret.library
        let snippets: [LauncherSnippet]
        if settings.isToolEnabled(.snippets) {
            snippets = search.isEmpty
                ? library.snippets
                : CaretLauncherResults.snippets(matching: search, in: library, now: .now)
        } else {
            snippets = []
        }
        let values = CaretLauncherResults.values(
            matching: search, now: .now, locale: .current, timeZone: .current,
            includeCalculation: settings.isToolEnabled(.calc)
        )
        return snippets.map(ClipboardPanelRow.snippet) + values.map(ClipboardPanelRow.value)
    }

    var rows: [ClipboardPanelRow] { supplements + clips.map(ClipboardPanelRow.clip) }
    var numberedRows: [ClipboardPanelRow] {
        let candidates = rows.filter { $0.clip?.isPinned != true }
        return Array((candidates.isEmpty ? rows : candidates).prefix(9))
    }

    var focusedID: ClipboardPanelRow.ID? { focusedSupplement ?? selection.focusedID.map(ClipboardPanelRow.ID.clip) }

    var focused: ClipboardPanelRow? {
        if let focusedSupplement { return supplements.first { $0.id == focusedSupplement } }
        return clips.first { $0.id == selection.focusedID }.map(ClipboardPanelRow.clip)
    }

    var selectedClips: [ClipboardItem] { selection.selectedItems(in: clips) }
    var isEditing: Bool { editor != nil || isEditingTag }

    func open(tall: Bool, clipID: UUID?, caret: ClipboardCaretSession?) {
        self.caret = caret
        captureAtOpen = store.lastInsertedClipID
        exclusions = caret == nil ? nil : LauncherClipExclusions(settings.excludedBundleIDs)
        smartSearch.queryDidChange()
        query = ""
        self.tall = tall
        grid = false
        showsPreview = false
        editor = nil
        editorClip = nil
        rewriteResult = nil
        rewriteClipID = nil
        rewriteHiddenCount = 0
        rewriteMeter = nil
        isEditingTag = false
        selectDefault(clipID)
        focusRequest &+= 1
    }

    func search(_ text: String) {
        smartSearch.queryDidChange()
        query = text
        selectDefault()
    }

    func interpret() {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return }
        smartSearch.interpret(phrase) { [store] phrase in
            if let interpretation = await FoundationModelQueryParser().parse(phrase) {
                let results = interpretation.apply(to: store.filteredItems(search: "", activeTag: nil))
                return .init(items: results, usedLiteralFallback: false)
            }
            return .init(items: store.filteredItems(search: phrase, activeTag: nil), usedLiteralFallback: true)
        }
    }

    func selectDefault(_ id: UUID? = nil) {
        if id == nil, let first = supplements.first {
            select(first)
        } else {
            focusedSupplement = nil
            selection.selectDefault(in: clips, preferredID: id)
        }
    }

    func select(_ row: ClipboardPanelRow, modifiers: NSEvent.ModifierFlags = []) {
        if let item = row.clip {
            focusedSupplement = nil
            let items = clips
            if modifiers.contains(.command) {
                selection.toggle(item.id, in: items)
            } else if modifiers.contains(.shift) {
                selection.extend(to: item.id, in: items)
            } else {
                selection.selectSingle(item.id, in: items)
            }
        } else {
            focusedSupplement = row.id
            selection.clear()
        }
    }

    func move(_ delta: Int, extending: Bool = false, wraps: Bool = false) {
        if extending, focusedSupplement == nil {
            selection.extendByOne(delta, in: clips)
            return
        }
        let rows = rows
        guard !rows.isEmpty else { return }
        let focus = focusedID
        let index = rows.firstIndex { $0.id == focus } ?? -1
        let next = index + delta
        let target = wraps ? (next % rows.count + rows.count) % rows.count : max(0, min(rows.count - 1, next))
        select(rows[target])
    }

    func reconcile() {
        guard focusedSupplement == nil else {
            if focused == nil { selectDefault() }
            return
        }
        if selection.focusedID == nil { selectDefault() }
        else { selection.reconcile(with: clips) }
    }

    func showGrid(_ enabled: Bool) {
        grid = enabled
        if focused == nil { selectDefault() }
        else { reconcile() }
    }
}
