// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The Saved tab: saved text and links as one list. Tap copies the text, or opens the link.
struct SavedListView: View {
    let library: IOSLauncherLibraryStore
    let history: ClipStore
    let query: String
    let announce: (_ message: String, _ isError: Bool) -> Void
    @Binding var editor: SavedDraft?

    @State private var quicklinkQuery: IOSQuicklinkQuery?
    @State private var deletion: Deletion?
    @State private var loadFailed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    private struct Deletion {
        let id = UUID()
        let name: String
        let removal: SavedRemoval
    }

    private var items: [SavedItem] {
        let all = library.isReady ? library.libraryForSync.savedItems : []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return all }
        return all.filter { item in
            item.name.localizedCaseInsensitiveContains(needle)
                || item.keyword?.localizedCaseInsensitiveContains(needle) == true
                || item.content.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        let shown = items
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
                List(shown) { item in
                    Button { open(item) } label: { SavedRow(item: item) }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .alignmentGuide(.listRowSeparatorLeading) { _ in IOSMetric.rowSeparatorLeading }
                        .contextMenu { menu(for: item) }
                }
                .listStyle(.plain)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let deletion {
                UndoDeleteBanner(message: "Deleted “\(deletion.name)”", onUndo: undo, onDismiss: { self.deletion = nil })
            }
        }
        .sheet(item: $quicklinkQuery) { pending in
            NavigationStack { IOSQuicklinkQueryView(query: pending, open: openLink) }
                .presentationDetents([.medium])
        }
        .task { load() }
        .task(id: deletion?.id) {
            guard let deleted = deletion?.id else { return }
            do {
                try await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds))
            } catch {
                return
            }
            if deletion?.id == deleted { withAnimation(IOSMotion.state(reduceMotion)) { deletion = nil } }
        }
    }

    @ViewBuilder private func menu(for item: SavedItem) -> some View {
        Button { open(item) } label: {
            Label(item.kind == .link ? "Open" : "Copy", systemImage: item.kind == .link ? "arrow.up.right" : "doc.on.doc")
        }
        Button { editor = SavedDraft(item) } label: { Label("Edit…", systemImage: "pencil") }
        Divider()
        Button(role: .destructive) { delete(item) } label: { Label("Delete", systemImage: "trash") }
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

    private func open(_ item: SavedItem) {
        switch item.kind {
        case .text:
            copy(item.content)
        case .link:
            guard let link = library.libraryForSync.quicklinks.first(where: { $0.id == item.id }) else { return }
            if link.takesQuery {
                quicklinkQuery = IOSQuicklinkQuery(link: link)
            } else if let url = link.url(query: nil) {
                openLink(url)
            } else {
                announce("Yank couldn’t open the link.", true)
            }
        }
    }

    private func copy(_ source: String) {
        let template = LauncherSnippetTemplate(source)
        var clipboard = ""
        if template.usesClipboard {
            let visibleClips = PendingDeletePolicy.visibleItems(history.items, pending: history.pendingDeletion)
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

    private func delete(_ item: SavedItem) {
        do {
            var current = library.libraryForSync
            guard let removal = current.deleteSavedItem(item.id, now: try ItemTime(.now).date) else {
                throw LauncherLibraryError.itemDeleted
            }
            try library.replaceLibraryForSync(current)
            withAnimation(IOSMotion.state(reduceMotion)) { deletion = Deletion(name: item.name, removal: removal) }
            UIAccessibility.post(notification: .announcement, argument: "Deleted “\(item.name)”. Double tap Undo to restore.")
        } catch {
            announce("Yank couldn’t delete this.", true)
        }
    }

    private func undo() {
        guard let deletion else { return }
        do {
            var current = library.libraryForSync
            guard current.undoDelete(deletion.removal, now: try ItemTime(.now).date) else {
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
    let item: SavedItem

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: Space.lg) {
            Image(systemName: item.kind == .link ? "globe" : "text.alignleft")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: IOSMetric.listIconSize, height: IOSMetric.listIconSize)
                .accessibilityHidden(true)
            Text(item.name)
                .font(.yank(.body))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let keyword = item.keyword {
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
