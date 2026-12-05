// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum IOSLibraryScope: String, CaseIterable, Identifiable {
    case snippets = "Snippets"
    case quicklinks = "Quicklinks"

    var id: Self { self }
    var itemName: String { self == .snippets ? "Snippet" : "Quicklink" }
    var draftKind: LauncherLibraryDraft.Kind { self == .snippets ? .snippet : .quicklink }
    var searchPrompt: String { "Search \(rawValue.lowercased())" }
}

struct IOSLauncherLibraryView: View {
    let theme: AppTheme
    let history: ClipStore?
    let fixtureClipboard: String?

    @State private var store: IOSLauncherLibraryStore
    @State private var scope: IOSLibraryScope
    @State private var editor: LauncherLibraryDraft?
    @State private var quicklinkQuery: IOSQuicklinkQuery?
    @State private var search = ""
    @State private var selectedID: UUID?
    @State private var deletion: Deletion?
    @State private var loadFailed = false
    @State private var errorMessage: String?
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    init(
        store: IOSLauncherLibraryStore, theme: AppTheme, history: ClipStore? = nil,
        scope: IOSLibraryScope = .snippets, editor: LauncherLibraryDraft? = nil,
        quicklinkQuery: IOSQuicklinkQuery? = nil, fixtureClipboard: String? = nil
    ) {
        self.theme = theme
        self.history = history
        self.fixtureClipboard = fixtureClipboard
        _store = State(initialValue: store)
        _scope = State(initialValue: scope)
        _editor = State(initialValue: editor)
        _quicklinkQuery = State(initialValue: quicklinkQuery)
    }

    private struct Deletion {
        let entry: Entry
        let date: Date
    }

    private enum Entry: Identifiable {
        case snippet(LauncherSnippet)
        case quicklink(LauncherQuicklink)

        var id: UUID {
            switch self {
            case .snippet(let snippet): snippet.id
            case .quicklink(let link): link.id
            }
        }

        var name: String {
            switch self {
            case .snippet(let snippet): snippet.name
            case .quicklink(let link): link.name
            }
        }

        var scope: IOSLibraryScope {
            switch self {
            case .snippet: .snippets
            case .quicklink: .quicklinks
            }
        }
    }

    private var entries: [Entry] {
        switch scope {
        case .snippets: store.libraryForSync.snippets.map(Entry.snippet)
        case .quicklinks: store.libraryForSync.quicklinks.map(Entry.quicklink)
        }
    }

    private enum NewestClipText {
        case ready(ClipboardItem)
        case unavailable
        case none
    }

    private var newestClipText: NewestClipText {
        guard let history else { return .none }
        let visible = PendingDeletePolicy.visibleItems(history.items, pending: history.pendingDeletion)
        guard let newest = visible.max(by: { $0.timestamp < $1.timestamp }) else { return .none }
        if newest.type == .text, !newest.isTruncated { return .ready(newest) }
        return .unavailable
    }

    private var clipboardPreview: String? {
        if let fixtureClipboard { return fixtureClipboard }
        if case .ready(let clip) = newestClipText { return clip.excerpt }
        return nil
    }

    var body: some View {
        let all = entries
        let visible = matching(all)
        let selected = visible.first { $0.id == selectedID } ?? visible.first
        VStack(spacing: 0) {
            scopeChips
            if store.isReady {
                if all.isEmpty {
                    emptyLibrary
                } else if visible.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    rows(visible, selected: selected?.id)
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Library unavailable", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again", action: load)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.yankSurface)
        .navigationTitle(scope.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $search,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text(scope.searchPrompt).foregroundColor(.yankTextTertiary)
        )
        .toolbar {
            if store.isReady && (!all.isEmpty || (scope == .snippets && clipboardPreview != nil)) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { newEntry() } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New \(scope.itemName)")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let selected { actionBar(selected) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let deletion {
                UndoDeleteBanner(message: "\(deletion.entry.scope.itemName) deleted", onUndo: undo)
            }
        }
        .sheet(item: $editor) { draft in
            NavigationStack {
                IOSLauncherLibraryEditor(draft: draft, store: store)
            }
            .tint(theme.foreground)
        }
        .sheet(item: $quicklinkQuery) { query in
            NavigationStack {
                IOSQuicklinkQueryView(query: query, open: open)
            }
            .tint(theme.foreground)
        }
        .alert("Library", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task { load() }
        .task(id: deletion?.date) {
            guard deletion != nil else { return }
            do { try await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds)) }
            catch { return }
            withAnimation(IOSMotion.state(reduceMotion)) { deletion = nil }
        }
        .onChange(of: search) {
            selectedID = nil
            copied = false
        }
        .onChange(of: selected?.id) { copied = false }
    }

    private var scopeChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.sm) {
                ForEach(IOSLibraryScope.allCases) { item in
                    let isSelected = scope == item
                    Button {
                        scope = item
                        selectedID = nil
                        search = ""
                    } label: {
                        Text(item.rawValue)
                            .font(.yank(.caption, weight: .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.yankTextTertiarySelected)
                            .padding(.horizontal, Space.lg)
                            .padding(.vertical, Space.xs)
                            .background(isSelected ? theme.color.opacity(0.22) : Color.yankSubtleFill, in: Capsule())
                            .overlay {
                                if isSelected { Capsule().strokeBorder(theme.foreground, lineWidth: Stroke.focusRing) }
                            }
                            .frame(minHeight: ControlTarget.touch)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, Space.xxl)
        }
        .scrollIndicators(.hidden)
    }

    private var emptyLibrary: some View {
        let preview = scope == .snippets ? clipboardPreview : nil
        return ScrollView {
            Button {
                if preview != nil {
                    Task {
                        guard let text = await clipboardText() else {
                            errorMessage = "The newest clip isn't available. Open it from History to copy it."
                            return
                        }
                        editor = LauncherLibraryDraft(kind: .snippet, content: text)
                    }
                } else {
                    newEntry()
                }
            } label: {
                IOSLibraryRow(
                    title: preview == nil ? "New \(scope.itemName)" : "Keep Clipboard as Snippet",
                    detail: preview.map { AttributedString($0) },
                    glyph: preview == nil ? "plus" : ClipKind.note.glyph,
                    keyword: nil, selected: true, theme: theme
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Space.md)
            .padding(.top, Space.sm)
        }
    }

    private func matching(_ all: [Entry]) -> [Entry] {
        guard !search.allSatisfy(\.isWhitespace) else { return all }
        let commands = scope == .snippets ? store.libraryForSync.snippetCommands : store.libraryForSync.quicklinkCommands
        let entriesByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id.uuidString, $0) })
        var registry = LauncherCommandRegistry()
        let provider = scope == .snippets ? LauncherLibrary.snippetProvider : LauncherLibrary.quicklinkProvider
        registry.replaceCommands(of: provider, with: commands)
        return LauncherSearch.commands(
            matching: search, in: registry, usage: LauncherUsage(), now: .now, limit: all.count
        ).compactMap { entriesByID[$0.id.name] }
    }

    private func rows(_ entries: [Entry], selected: UUID?) -> some View {
        List(entries) { entry in
            Button { selectedID = entry.id } label: {
                row(entry, selected: entry.id == selected)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(entry.id == selected ? .isSelected : [])
            .swipeActions {
                Button(role: .destructive) { delete(entry) } label: { Label("Delete", systemImage: "trash") }
                Button { edit(entry) } label: { Label("Edit", systemImage: "pencil") }
                    .tint(theme.foreground)
            }
            .listRowInsets(EdgeInsets(top: Space.xxs, leading: Space.md, bottom: 0, trailing: Space.md))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private func row(_ entry: Entry, selected: Bool) -> IOSLibraryRow {
        switch entry {
        case .snippet(let snippet):
            let kind = ClipKind.classify(text: snippet.text)
            return IOSLibraryRow(
                title: snippet.name, detail: AttributedString(snippet.previewLine),
                glyph: kind == .note ? nil : kind.glyph, keyword: snippet.keyword,
                selected: selected, theme: theme
            )
        case .quicklink(let link):
            return IOSLibraryRow(title: link.name, detail: addressPreview(link.address), glyph: nil, keyword: nil,
                                 selected: selected, theme: theme)
        }
    }

    private func addressPreview(_ address: String) -> AttributedString {
        let parts = address.components(separatedBy: LauncherQuicklink.queryPlaceholder)
        var slot = AttributedString("Search term")
        slot.backgroundColor = Color.yankSubtleFill
        var preview = AttributedString(parts[0])
        for part in parts.dropFirst() {
            preview += slot
            preview += AttributedString(part)
        }
        return preview
    }

    private func actionBar(_ entry: Entry) -> some View {
        HStack {
            Menu {
                Button { edit(entry) } label: { Label("Edit", systemImage: "pencil") }
                Button(role: .destructive) { delete(entry) } label: { Label("Delete", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: ControlTarget.touch, height: ControlTarget.touch)
            }
            .accessibilityLabel("\(entry.scope.itemName) actions")
            Text(entry.name)
                .font(.yank(.footnote))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: Space.sm)
            Button {
                switch entry {
                case .snippet(let snippet):
                    Task { await copy(snippet) }
                case .quicklink(let link):
                    if link.takesQuery {
                        quicklinkQuery = IOSQuicklinkQuery(link: link)
                    } else if let url = link.url(query: nil) {
                        open(url)
                    } else {
                        errorMessage = "Enter a full address, such as https://example.com."
                    }
                }
            } label: {
                Text(entry.scope == .snippets ? (copied ? "Copied" : "Copy") : "Open")
                    .font(.yank(.subheadline, weight: .semibold))
                    .foregroundStyle(theme.onAccent)
                    .padding(.horizontal, Space.xl)
                    .frame(minHeight: ControlTarget.touch)
                    .background(theme.color, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.scope == .snippets ? "Copy \(entry.name)" : "Open \(entry.name)")
        }
        .padding(.horizontal, Space.lg)
        .padding(.vertical, Space.sm)
        .background(Color.yankSurface)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.yankHairline).frame(height: Hairline.width)
        }
    }

    private func load() {
        do {
            try store.loadIfNeeded()
            loadFailed = false
        } catch {
            loadFailed = true
            clipStoreLog.error("Could not read the launcher library.")
        }
    }

    private func newEntry() {
        editor = LauncherLibraryDraft(kind: scope.draftKind)
    }

    private func edit(_ entry: Entry) {
        switch entry {
        case .snippet(let snippet):
            let keyword = snippet.keyword.flatMap {
                store.libraryForSync.snippet(withKeyword: $0)?.id == snippet.id ? $0 : nil
            }
            editor = LauncherLibraryDraft(snippet, keyword: keyword)
        case .quicklink(let link):
            editor = LauncherLibraryDraft(link)
        }
    }

    private func clipboardText() async -> String? {
        if let fixtureClipboard { return fixtureClipboard }
        guard let history else { return nil }
        switch newestClipText {
        case .ready(let clip):
            return await history.fullText(for: clip)
        case .unavailable:
            return nil
        case .none:
            return ""
        }
    }

    private func copy(_ snippet: LauncherSnippet) async {
        let template = LauncherSnippetTemplate(snippet.text)
        let clipboard: String
        if template.usesClipboard {
            if case .unavailable = newestClipText {
                errorMessage = "The newest clip isn't available. Open it from History to copy it."
                return
            }
            guard let text = await clipboardText() else {
                errorMessage = "The newest clip isn't available. Open it from History to copy it."
                return
            }
            clipboard = text
        } else {
            clipboard = ""
        }
        let text = template.expand(clipboard: clipboard, now: .now, locale: .current, timeZone: .current).text
        guard history?.copySnippetToPasteboard(text) ?? true else {
            errorMessage = "Yank couldn’t copy the snippet."
            return
        }
        if selectedID == nil || selectedID == snippet.id { copied = true }
        UIAccessibility.post(notification: .announcement, argument: "Copied")
    }

    private func open(_ url: URL) {
        guard history != nil else { return }
        openURL(url) { accepted in
            if !accepted { errorMessage = "Yank couldn’t open the link." }
        }
    }

    private func delete(_ entry: Entry) {
        do {
            var library = store.libraryForSync
            let date = try ItemTime(.now).date
            let removed: (entry: Entry, deletedAt: Date)?
            switch entry {
            case .snippet:
                removed = library.deleteSnippet(entry.id, now: date).map { (.snippet($0.item), $0.deletedAt) }
            case .quicklink:
                removed = library.deleteQuicklink(entry.id, now: date).map { (.quicklink($0.item), $0.deletedAt) }
            }
            guard let removed else { throw LauncherLibraryError.itemDeleted }
            try store.replaceLibraryForSync(library)
            withAnimation(IOSMotion.state(reduceMotion)) {
                deletion = Deletion(entry: removed.entry, date: removed.deletedAt)
            }
            UIAccessibility.post(notification: .announcement, argument: "\(entry.scope.itemName) deleted. Double tap Undo to restore.")
        } catch {
            errorMessage = "Yank couldn’t delete the \(entry.scope.itemName.lowercased())."
        }
    }

    private func undo() {
        guard let deletion else { return }
        do {
            let date = try ItemTime(.now).date
            var library = store.libraryForSync
            let restored: Bool
            switch deletion.entry {
            case .snippet(let snippet):
                restored = library.undoDelete(snippet, deletedAt: deletion.date, now: date)
            case .quicklink(let link):
                restored = library.undoDelete(link, deletedAt: deletion.date, now: date)
            }
            guard restored else {
                self.deletion = nil
                errorMessage = "This \(deletion.entry.scope.itemName.lowercased()) has changed."
                return
            }
            try store.replaceLibraryForSync(library)
            withAnimation(IOSMotion.state(reduceMotion)) { self.deletion = nil }
        } catch {
            errorMessage = "Yank couldn’t undo the deletion."
        }
    }
}

private struct IOSLibraryRow: View {
    let title: String
    let detail: AttributedString?
    let glyph: String?
    let keyword: String?
    let selected: Bool
    let theme: AppTheme

    @ScaledMetric(relativeTo: .subheadline) private var titleSize = TypeScale.input
    @ScaledMetric(relativeTo: .caption) private var detailSize = TypeScale.caption
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    rowText
                    if let keyword {
                        badge(keyword).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                HStack(spacing: Space.lg) {
                    rowText
                    if let keyword { badge(keyword) }
                }
            }
        }
        .padding(.leading, Space.xxl)
        .padding(.trailing, Space.lg)
        .padding(.vertical, Space.sm)
        .frame(minHeight: ControlTarget.touch + Space.xs)
        .overlay(alignment: .leading) {
            if let glyph {
                Image(systemName: glyph)
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(secondaryInk)
                    .frame(width: Space.xxl)
                    .accessibilityHidden(true)
            }
        }
        .background(selected ? theme.color.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: Radius.lg))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: Radius.lg).strokeBorder(theme.foreground, lineWidth: Stroke.focusRing)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var secondaryInk: Color { selected ? .yankTextTertiarySelected : .yankTextTertiary }

    private var rowText: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(title)
                .font(.system(size: titleSize, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            if let detail {
                Text(detail)
                    .font(.system(size: detailSize))
                    .foregroundStyle(secondaryInk)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func badge(_ keyword: String) -> some View {
        Text(keyword)
            .lineLimit(1)
            .font(.system(size: detailSize, weight: .medium))
            .padding(.horizontal, Space.sm)
            .padding(.vertical, Space.hair)
            .foregroundStyle(Color.yankTextTertiarySelected)
            .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.sm))
    }
}
