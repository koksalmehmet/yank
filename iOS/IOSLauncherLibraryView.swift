// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

/// The Saved tab: text and links, notes, saved pages, meetings and files, in the groups the person made. Tap
/// copies the text, opens the link, or opens the note, page, meeting or file.
struct SavedListView: View {
    let library: IOSLauncherLibraryStore
    let saved: IOSSavedStore
    let notices: IOSNoticeStore
    let settings: IOSSettings
    let history: ClipStore
    let query: String
    /// Files stay on this phone when the account does not sync them to a server.
    let filesStayLocal: Bool
    let announce: (_ message: String, _ isError: Bool) -> Void
    @Binding var editor: SavedDraft?

    @State private var quicklinkQuery: IOSQuicklinkQuery?
    @State private var presented: Presented?
    @State private var grouping: SavedEntry?
    @State private var renaming: SavedEntry?
    @State private var newName = ""
    @State private var deletion: Deletion?
    @State private var loadFailed = false
    @State private var digest: IOSDailyDigest?
    @AppStorage("yank.digestHiddenDay") private var digestHiddenDay = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    private enum Presented: Identifiable {
        case note(UUID)
        case page(UUID)
        case file(UUID)
        case meeting(UUID)

        var id: UUID {
            switch self {
            case .note(let id), .page(let id), .file(let id), .meeting(let id): id
            }
        }
    }

    private enum Removal {
        case item(SavedRemoval)
        case record(SavedRecord)
    }

    private struct Deletion {
        let id = UUID()
        let name: String
        let removal: Removal
    }

    private var sections: [SavedSection] {
        SavedSection.sections(
            items: library.isReady ? library.libraryForSync.savedItems : [],
            records: saved.isReady ? saved.records : [],
            query: query
        )
    }

    private var groups: [String] {
        Set(sections.compactMap(\.group)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var body: some View {
        let shown = sections
        Group {
            if loadFailed {
                ContentUnavailableView {
                    Text("Saved isn’t available")
                } actions: {
                    Button("Try again", action: load)
                }
            } else if shown.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView { Text("Save a clip. It shows up here.") }
                } else {
                    ContentUnavailableView { Text("No saved items match “\(query)”.") }
                }
            } else {
                List {
                    if query.isEmpty, let digest, !digest.isEmpty, digestHiddenDay != Self.today {
                        IOSDigestCard(digest: digest) { digestHiddenDay = Self.today }
                            .listRowInsets(EdgeInsets(top: Space.lg, leading: Space.xl, bottom: Space.lg, trailing: Space.xl))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(shown) { section in
                        Section {
                            ForEach(section.entries) { entry in
                                Button { open(entry) } label: { SavedRow(entry: entry, detail: detail(for: entry)) }
                                    .buttonStyle(.plain)
                                    .listRowInsets(EdgeInsets())
                                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                                    .listRowBackground(Color.yankRaised)
                                    .listRowSeparatorTint(.yankHairline)
                                    .contextMenu { menu(for: entry) }
                            }
                        } header: {
                            if let group = section.group { Text(group).yankSectionLabel() }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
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
        .sheet(item: $presented) { destination in
            NavigationStack { destinationView(destination) }
        }
        .sheet(item: $grouping) { entry in
            NavigationStack {
                SavedGroupPicker(groups: groups, current: entry.group) { setGroup($0, for: entry) }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let renaming { rename(renaming) } }
            Button("Cancel", role: .cancel) {}
        }
        .task { load() }
        .task(id: saved.savedForSync) { refreshDigest() }
        .task(id: deletion?.id) {
            guard let deleted = deletion?.id else { return }
            do {
                try await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds))
            } catch {
                return
            }
            if deletion?.id == deleted {
                withAnimation(IOSMotion.state(reduceMotion)) { deletion = nil }
                saved.pruneDeletedFiles()
            }
        }
    }

    private static var today: Int {
        Int(Date().timeIntervalSince1970 / IOSDailyDigest.secondsPerDay)
    }

    /// The morning card, built from what is saved now. It shows here as well as in the notification.
    private func refreshDigest() {
        guard settings.syncedFields.digest.enabled else {
            digest = nil
            return
        }
        do {
            try notices.loadIfNeeded()
        } catch {
            clipStoreLog.error("Could not read what the daily card is built from.")
            digest = nil
            return
        }
        digest = IOSDailyDigest.build(records: saved.savedForSync, notices: notices.noticesForSync, now: Date())
    }

    @ViewBuilder private func destinationView(_ destination: Presented) -> some View {
        switch destination {
        case .note(let id):
            IOSSavedNoteEditor(store: saved, noteID: id)
        case .page(let id):
            IOSSavedReader(recordID: id, store: saved, groups: groups)
        case .file(let id):
            if let record = saved.record(id: id) {
                IOSSavedFilePreview(record: record, store: saved)
            }
        case .meeting(let id):
            IOSMeetingView(recordID: id, store: saved)
        }
    }

    @ViewBuilder private func menu(for entry: SavedEntry) -> some View {
        switch entry {
        case .item(let item):
            Button { open(entry) } label: {
                Label(item.kind == .link ? "Open" : "Copy", systemImage: item.kind == .link ? "arrow.up.right" : "doc.on.doc")
            }
            Button { editor = SavedDraft(item) } label: { Label("Edit…", systemImage: "pencil") }
        case .record(let record):
            Button { open(entry) } label: { Label("Open", systemImage: "arrow.up.right") }
            if record.kind == .page, let address = record.address, let url = URL(string: address) {
                Button { openURL(url) } label: { Label("Open original", systemImage: "safari") }
            }
            Button {
                newName = record.name
                renaming = entry
            } label: { Label("Rename…", systemImage: "pencil") }
        }
        Button { grouping = entry } label: { Label("Group…", systemImage: "folder") }
        Divider()
        Button(role: .destructive) { delete(entry) } label: { Label("Delete", systemImage: "trash") }
    }

    private func detail(for entry: SavedEntry) -> String? {
        switch entry {
        case .item(let item):
            return item.keyword
        case .record(let record):
            // The disk is asked only for the one row that shows whether its file is here.
            let asksDisk = record.kind == .file && !filesStayLocal
            return SavedRowWords.detail(
                for: record, filesStayLocal: filesStayLocal,
                fileIsHere: !asksDisk || saved.hasFile(id: record.id, name: .content)
            )
        }
    }

    // MARK: - Actions

    private func load() {
        do {
            try library.loadIfNeeded()
            try saved.loadIfNeeded()
            loadFailed = false
        } catch {
            loadFailed = true
            clipStoreLog.error("Could not read the launcher library.")
        }
    }

    private func open(_ entry: SavedEntry) {
        switch entry {
        case .item(let item):
            open(item)
        case .record(let record):
            switch record.kind {
            case .note: presented = .note(record.id)
            case .page: presented = .page(record.id)
            case .file:
                guard saved.hasFile(id: record.id, name: .content) else {
                    announce("This file isn’t on this phone yet.", true)
                    return
                }
                presented = .file(record.id)
            case .meeting: presented = .meeting(record.id)
            case nil: break
            }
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

    private func setGroup(_ group: String?, for entry: SavedEntry) {
        do {
            switch entry {
            case .item(let item):
                var current = library.libraryForSync
                try current.saveItem(id: item.id, name: item.name, keyword: item.keyword, content: item.content,
                                     group: group, now: try ItemTime(.now).date)
                try library.replaceLibraryForSync(current)
            case .record(let record):
                try saved.update(id: record.id) { $0.setGroup(group, now: $1) }
            }
        } catch {
            announce("Yank couldn’t change the group.", true)
        }
    }

    private func rename(_ entry: SavedEntry) {
        guard case .record(let record) = entry else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try saved.update(id: record.id) { $0.setName(name, now: $1) }
        } catch {
            announce("Yank couldn’t rename this.", true)
        }
    }

    private func delete(_ entry: SavedEntry) {
        do {
            let removal: Removal
            switch entry {
            case .item(let item):
                var current = library.libraryForSync
                guard let removed = current.deleteSavedItem(item.id, now: try ItemTime(.now).date) else {
                    throw LauncherLibraryError.itemDeleted
                }
                try library.replaceLibraryForSync(current)
                removal = .item(removed)
            case .record(let record):
                guard let original = try saved.delete(id: record.id) else { throw LauncherLibraryError.itemDeleted }
                removal = .record(original)
            }
            withAnimation(IOSMotion.state(reduceMotion)) { deletion = Deletion(name: entry.name, removal: removal) }
            UIAccessibility.post(notification: .announcement, argument: "Deleted “\(entry.name)”. Double tap Undo to restore.")
        } catch {
            announce("Yank couldn’t delete this.", true)
        }
    }

    private func undo() {
        guard let deletion else { return }
        do {
            switch deletion.removal {
            case .item(let removal):
                var current = library.libraryForSync
                guard current.undoDelete(removal, now: try ItemTime(.now).date) else {
                    self.deletion = nil
                    announce("This item has changed.", true)
                    return
                }
                try library.replaceLibraryForSync(current)
            case .record(let original):
                try saved.restore(original)
            }
            withAnimation(IOSMotion.state(reduceMotion)) { self.deletion = nil }
        } catch {
            announce("Yank couldn’t undo the deletion.", true)
        }
    }
}

private struct SavedRow: View {
    let entry: SavedEntry
    let detail: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var symbol: String {
        switch entry {
        case .item(let item): item.kind == .link ? "globe" : "text.alignleft"
        case .record(let record): SavedRowWords.symbol(for: record)
        }
    }

    var body: some View {
        HStack(spacing: Space.lg) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: IOSMetric.listIconSize, height: IOSMetric.listIconSize)
                .accessibilityHidden(true)
            Text(entry.name)
                .font(.yank(.body))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(entryIsKeyword ? .system(.footnote, design: .monospaced) : .yank(.footnote))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .frame(minHeight: IOSMetric.listRowHeight)
        .contentShape(Rectangle())
    }

    private var entryIsKeyword: Bool {
        if case .item = entry { true } else { false }
    }
}
