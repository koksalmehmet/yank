// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The Saved tab: snippets, quicklinks and kept clips as one list. Tap copies, or opens a quicklink.
struct SavedListView: View {
    let library: IOSLauncherLibraryStore
    let history: ClipStore
    let query: String
    let announce: (_ message: String, _ isError: Bool) -> Void
    @Binding var editor: LauncherLibraryDraft?

    @State private var quicklinkQuery: IOSQuicklinkQuery?
    @State private var deletion: Deletion?
    @State private var loadFailed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    private struct Deletion {
        let entry: SavedEntry
        let snippet: LauncherSnippet?
        let link: LauncherQuicklink?
        let date: Date
    }

    private var visibleClips: [ClipboardItem] {
        PendingDeletePolicy.visibleItems(history.items, pending: history.pendingDeletion)
    }

    private var entries: [SavedEntry] {
        let all = SavedEntry.entries(library: library.isReady ? library.libraryForSync : nil, clips: visibleClips)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return all }
        return all.filter { entry in
            entry.name.localizedCaseInsensitiveContains(needle)
                || entry.keyword?.localizedCaseInsensitiveContains(needle) == true
                || searchableText(of: entry)?.localizedCaseInsensitiveContains(needle) == true
        }
    }

    var body: some View {
        let shown = entries
        Group {
            if loadFailed {
                ContentUnavailableView {
                    Text("Saved isn’t available")
                } actions: {
                    Button("Try Again", action: load)
                }
            } else if shown.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView {
                        Text("Nothing saved yet")
                    } description: {
                        Text("Touch and hold a clip, then choose Save.")
                    }
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                List(shown) { entry in
                    Button { open(entry) } label: { SavedRow(entry: entry) }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .alignmentGuide(.listRowSeparatorLeading) { _ in IOSMetric.rowSeparatorLeading }
                        .contextMenu { menu(for: entry) }
                }
                .listStyle(.plain)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let deletion {
                UndoDeleteBanner(message: "\(deletion.entry.name) deleted", onUndo: undo, onDismiss: { self.deletion = nil })
            }
        }
        .sheet(item: $quicklinkQuery) { pending in
            NavigationStack { IOSQuicklinkQueryView(query: pending, open: openLink) }
                .presentationDetents([.medium])
        }
        .task { load() }
    }

    @ViewBuilder private func menu(for entry: SavedEntry) -> some View {
        Button { open(entry) } label: {
            Label(entry.isLink ? "Open" : "Copy", systemImage: entry.isLink ? "arrow.up.right" : "doc.on.doc")
        }
        if entry.source != .clip {
            Button { edit(entry) } label: { Label("Edit…", systemImage: "pencil") }
        }
        Divider()
        Button(role: .destructive) { delete(entry) } label: {
            Label(entry.source == .clip ? "Remove from Saved" : "Delete", systemImage: "trash")
        }
    }

    // MARK: - Actions

    private func load() {
        do {
            try library.loadIfNeeded()
            loadFailed = false
        } catch {
            loadFailed = true
            clipStoreLog.error("Could not read the launcher library.")
        }
    }

    private func searchableText(of entry: SavedEntry) -> String? {
        switch entry.source {
        case .snippet: library.libraryForSync.snippets.first { $0.id == entry.id }?.text
        case .quicklink: library.libraryForSync.quicklinks.first { $0.id == entry.id }?.address
        case .clip: nil
        }
    }

    private func open(_ entry: SavedEntry) {
        switch entry.source {
        case .snippet:
            guard let snippet = library.libraryForSync.snippets.first(where: { $0.id == entry.id }) else { return }
            Task { await copy(snippet) }
        case .quicklink:
            guard let link = library.libraryForSync.quicklinks.first(where: { $0.id == entry.id }) else { return }
            if link.takesQuery {
                quicklinkQuery = IOSQuicklinkQuery(link: link)
            } else if let url = link.url(query: nil) {
                openLink(url)
            }
        case .clip:
            guard let item = visibleClips.first(where: { $0.id == entry.id }) else { return }
            Task {
                let result = await history.copyToPasteboard(item)
                announce(result.bannerMessage, !result.succeeded)
            }
        }
    }

    private func copy(_ snippet: LauncherSnippet) async {
        let template = LauncherSnippetTemplate(snippet.text)
        var clipboard = ""
        if template.usesClipboard {
            guard let text = ClipboardItem.newest(in: visibleClips)?.snippetClipboardText else {
                announce("The latest clip isn’t available as text.", true)
                return
            }
            clipboard = text
        }
        let text = template.expand(clipboard: clipboard, now: .now, locale: .current, timeZone: .current).text
        if history.copySnippetToPasteboard(text) {
            announce("Copied", false)
        } else {
            announce("Yank couldn’t copy this.", true)
        }
    }

    private func openLink(_ url: URL) {
        openURL(url) { accepted in
            if !accepted { announce("Yank couldn’t open the link.", true) }
        }
    }

    private func edit(_ entry: SavedEntry) {
        let current = library.libraryForSync
        switch entry.source {
        case .snippet:
            guard let snippet = current.snippets.first(where: { $0.id == entry.id }) else { return }
            let keyword = snippet.keyword.flatMap { current.snippet(withKeyword: $0)?.id == snippet.id ? $0 : nil }
            editor = LauncherLibraryDraft(snippet, keyword: keyword)
        case .quicklink:
            guard let link = current.quicklinks.first(where: { $0.id == entry.id }) else { return }
            editor = LauncherLibraryDraft(link)
        case .clip:
            break
        }
    }

    private func delete(_ entry: SavedEntry) {
        if entry.source == .clip {
            guard let item = visibleClips.first(where: { $0.id == entry.id }) else { return }
            withAnimation(IOSMotion.spring(reduceMotion)) {
                if item.isPinned { history.togglePin(item) }
                if item.isBookmarked { history.toggleBookmark(item) }
            }
            return
        }
        do {
            var current = library.libraryForSync
            let date = try ItemTime(.now).date
            let removed: Deletion?
            if entry.source == .snippet {
                removed = current.deleteSnippet(entry.id, now: date).map {
                    Deletion(entry: entry, snippet: $0.item, link: nil, date: $0.deletedAt)
                }
            } else {
                removed = current.deleteQuicklink(entry.id, now: date).map {
                    Deletion(entry: entry, snippet: nil, link: $0.item, date: $0.deletedAt)
                }
            }
            guard let removed else { throw LauncherLibraryError.itemDeleted }
            try library.replaceLibraryForSync(current)
            withAnimation(IOSMotion.state(reduceMotion)) { deletion = removed }
            UIAccessibility.post(notification: .announcement, argument: "\(entry.name) deleted. Double tap Undo to restore.")
        } catch {
            announce("Yank couldn’t delete this.", true)
        }
    }

    private func undo() {
        guard let deletion else { return }
        do {
            var current = library.libraryForSync
            let date = try ItemTime(.now).date
            let restored: Bool
            if let snippet = deletion.snippet {
                restored = current.undoDelete(snippet, deletedAt: deletion.date, now: date)
            } else if let link = deletion.link {
                restored = current.undoDelete(link, deletedAt: deletion.date, now: date)
            } else {
                restored = false
            }
            guard restored else {
                self.deletion = nil
                announce("This item has changed.", true)
                return
            }
            try library.replaceLibraryForSync(current)
            withAnimation(IOSMotion.state(reduceMotion)) { self.deletion = nil }
        } catch {
            announce("Yank couldn’t undo the deletion.", true)
        }
    }
}

private struct SavedRow: View {
    let entry: SavedEntry

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: Space.lg) {
            Image(systemName: entry.isLink ? "globe" : "text.alignleft")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: IOSMetric.listIconSize, height: IOSMetric.listIconSize)
                .accessibilityHidden(true)
            Text(entry.name)
                .font(.yank(.body))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let keyword = entry.keyword {
                Text(keyword)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .frame(minHeight: IOSMetric.listRowHeight)
        .contentShape(Rectangle())
    }
}
