// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI

enum HistoryEmptyPresentation: Equatable {
    case syncFailed(String)
    case syncing
    case ready

    static func resolve(
        iCloudSignedOut: Bool,
        syncFailureMessage: String?,
        isAwaitingFirstSync: Bool
    ) -> Self {
        if iCloudSignedOut { return .ready }
        if let syncFailureMessage { return .syncFailed(syncFailureMessage) }
        if isAwaitingFirstSync { return .syncing }
        return .ready
    }
}

struct HistoryView: View {
    var store: ClipStore
    var settings: IOSSettings
    var iCloudSignedOut: Bool = false
    var onRetrySync: (() async -> Void)? = nil
    var syncRuntime: IOSAppRuntime? = nil
    var opensSyncSettings = false
    var onReviewCaptureMethods: (() -> Void)? = nil
    var pasteAccess: PasteAccessMonitor? = nil
    var libraryRequest = 0
    var libraryMakesSnippet = false
    @Binding var requestedClipID: UUID?

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var query = ""
    @State var appliedQuery = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State var activeTag: String?
    @State private var showSettings = false
    @State private var syncSettingsRequest = 0

    @State private var openItem: ClipboardItem?
    @State private var spotlightScrollID: UUID?
    @State private var leaveBridge = ClipLeaveBridge()
    @State private var showLibrary = false
    @State private var libraryEditor: LauncherLibraryDraft?

    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @State private var pendingShareWarning: String?
    @State private var shareTask: Task<Void, Never>?
    @State private var shareLinkTask: Task<Void, Never>?

    @State private var pressedItemID: UUID?
    @State private var capsuleMessage: CapsuleMessage?
    @State private var capsuleDismissTask: Task<Void, Never>?
    @State private var themePulse = 0

    private struct CapsuleMessage: Equatable {
        let id: UUID
        let text: String
        let symbol: String
        let isError: Bool
    }

    private var filtered: [ClipboardItem] {
        store.filteredItems(search: appliedQuery, activeTag: activeTag)
    }

    private var sections: [ClipSection] {
        ClipSectioning.summarySections(filtered)
    }

    private var isHistoryReadable: Bool {
        store.hasLoaded && !store.isAwaitingFirstUnlock && !store.storageUnavailable
    }

    private var visibleItems: [ClipboardItem] {
        PendingDeletePolicy.visibleItems(store.items, pending: store.pendingDeletion)
    }

    private var selectedItems: [ClipboardItem] { filtered.filter { selection.contains($0.id) } }
    private var allSelected: Bool { !filtered.isEmpty && filtered.allSatisfy { selection.contains($0.id) } }
    private var selectedAllPinned: Bool { !selectedItems.isEmpty && selectedItems.allSatisfy(\.isPinned) }
    private var selectedAllBookmarked: Bool { !selectedItems.isEmpty && selectedItems.allSatisfy(\.isBookmarked) }

    private var rowOrderKey: [String] {
        filtered.map { "\($0.id.uuidString)-\($0.isPinned)" }
    }

    private func isOpen(_ item: ClipboardItem) -> Bool {
        sizeClass == .regular && openItem?.id == item.id
    }

    private func canShareLink(_ item: ClipboardItem) -> Bool {
        guard !item.isTruncated,
              settings.syncRoute == .yourServer,
              let account = syncRuntime?.serverSync else { return false }
        return account.canShare(item)
    }

    var body: some View {
        if sizeClass == .regular {
            NavigationSplitView {
                browse.navigationSplitViewColumnWidth(min: 340, ideal: 380, max: 480)
            } detail: {
                NavigationStack { detailColumn }
            }
            .navigationSplitViewStyle(.balanced)
        } else {
            NavigationStack {
                browse.navigationDestination(item: $openItem) { item in
                    ClipDetailView(
                        item: item,
                        store: store,
                        settings: settings,
                        syncRuntime: syncRuntime,
                        leaveBridge: leaveBridge,
                        onCreatedCopy: handleCreatedPlainTextCopy
                    )
                    .id(item.id)
                }
            }
        }
    }

    private var isAwaitingFirstSync: Bool {
        store.items.isEmpty && store.firstSyncState == .syncing
    }

    private var firstSyncFailureMessage: String? {
        guard store.items.isEmpty else { return nil }
        return store.firstSyncState.failureMessage
    }

    private var emptyPresentation: HistoryEmptyPresentation {
        .resolve(
            iCloudSignedOut: iCloudSignedOut,
            syncFailureMessage: firstSyncFailureMessage,
            isAwaitingFirstSync: isAwaitingFirstSync
        )
    }

    private var browse: some View {
        Group {
            if !store.hasLoaded {
                loadingState
            } else if store.items.isEmpty {
                switch emptyPresentation {
                case .syncFailed(let message):
                    syncFailedState(message: message)
                case .syncing:
                    syncingState
                case .ready:
                    readyEmptyState
                }
            } else {
                content
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if store.storageUnavailable {
                    StorageUnavailableBanner()
                }
                if store.items.isEmpty && iCloudSignedOut {
                    ICloudSignedOutBanner(
                        isRestricted: store.syncFailureKind == .accountRestricted,
                        onUseWithoutICloud: { settings.syncEnabled = false }
                    )
                }
                if let pasteAccess, pasteAccess.isDenied {
                    PasteDeniedBanner()
                }
                if store.heldClipCount > 0 {
                    HeldClipsNotice(count: store.heldClipCount)
                }
                if !store.items.isEmpty, let received = store.syncClipsReceived {
                    SyncProgressLine(clipsReceived: received)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let pending = store.pendingDeletion {
                UndoDeleteBanner(message: PendingDeletePolicy.deletedMessage(count: pending.items.count)) {
                    performUndo()
                } onDismiss: {
                    commitDelete()
                }
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let capsuleMessage {
                FeedbackCapsule(
                    message: capsuleMessage.text,
                    symbol: capsuleMessage.symbol,
                    isError: capsuleMessage.isError
                )
                .id(capsuleMessage.id)
                .padding(.top, Space.md)
                .transition(reduceMotion ? .identity : .scale(scale: 0.90).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .animation(IOSMotion.snappy(reduceMotion), value: capsuleMessage)
        .animation(IOSMotion.state(reduceMotion), value: isAwaitingFirstSync)
        .animation(IOSMotion.state(reduceMotion), value: firstSyncFailureMessage)
        .animation(IOSMotion.state(reduceMotion), value: store.storageUnavailable)
        .animation(IOSMotion.state(reduceMotion), value: store.pendingDeletion != nil)
        .animation(IOSMotion.state(reduceMotion), value: settings.themeID)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(PlatformSearchModifier(query: $query, isEnabled: !store.items.isEmpty && !isSelecting))
        .onSubmit(of: .search) { applyTagSuggestion() }
        .onChange(of: query) { _, newValue in scheduleSearch(for: newValue) }
        .onChange(of: store.contentRevision) { _, _ in
            selection.formIntersection(Set(store.items.map(\.id)))
        }
        .onChange(of: libraryRequest) { _, request in
            guard request != 0, syncRuntime != nil else { return }
            libraryEditor = libraryMakesSnippet ? LauncherLibraryDraft(kind: .snippet) : nil
            showLibrary = true
        }
        .sheet(isPresented: $showLibrary, onDismiss: { libraryEditor = nil }) {
            if let syncRuntime {
                NavigationStack {
                    IOSLauncherLibraryView(
                        store: syncRuntime.library,
                        theme: settings.theme,
                        history: store,
                        editor: libraryEditor
                    )
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showLibrary = false }
                        }
                    }
                }
            }
        }
        .onChange(of: requestedClipID) { openRequestedClip() }
        .onChange(of: isHistoryReadable) { openRequestedClip() }
        .onChange(of: openItem?.id) { _, newID in
            if newID != spotlightScrollID { spotlightScrollID = nil }
        }
        .onChange(of: settings.themeID) { _, _ in
            themePulse &+= 1
        }
        .onChange(of: syncRuntime?.serverSync?.inboxArrivalPulse) { oldValue, newValue in
            guard let oldValue, let newValue, newValue > oldValue else { return }
            IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
            showCapsule("Arrived", symbol: "tray.and.arrow.down")
        }
        .onAppear { openRequestedClip() }
        .toolbar { toolbarContent }
        .animation(IOSMotion.state(reduceMotion), value: isSelecting)
        .animation(IOSMotion.state(reduceMotion), value: activeTag)
        .onChange(of: opensSyncSettings, initial: true) { _, open in
            if open { openSyncSettings() }
        }
        .onChange(of: syncRuntime?.serverSync?.recoveryKey?.accountID, initial: true) { _, key in
            if key != nil { openSyncSettings() }
            else { openRequestedClip() }
        }
        .onChange(of: syncRuntime?.serverSync?.keyChange != nil, initial: true) { _, changing in
            if changing { openSyncSettings() }
        }
        .onChange(of: syncRuntime?.controlSaveFeedback?.id, initial: true) { _, _ in
            guard let outcome = syncRuntime?.takeControlSaveFeedback() else { return }
            if outcome.isError {
                IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
            } else {
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
            }
            UIAccessibility.post(notification: .announcement, argument: outcome.bannerMessage)
            showCapsule(outcome.bannerMessage, symbol: outcome.bannerSymbol, isError: outcome.isError)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(
                store: store,
                settings: settings,
                syncRuntime: syncRuntime,
                syncSettingsRequest: syncSettingsRequest,
                onReviewSetup: onReviewCaptureMethods
            )
            .tint(settings.theme.foreground)
        }
        .sheet(isPresented: $showShare) { ShareSheet(items: shareItems) }
        .confirmationDialog(
            "Incomplete Share",
            isPresented: Binding(
                get: { pendingShareWarning != nil },
                set: { if !$0 { pendingShareWarning = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Share Anyway") {
                pendingShareWarning = nil
                guard !IOSAppLock.shared.isLocked else {
                    shareItems = []
                    return
                }
                showShare = true
            }
            Button("Cancel", role: .cancel) {
                pendingShareWarning = nil
                shareItems = []
            }
        } message: {
            if let pendingShareWarning {
                Text(pendingShareWarning)
            }
        }
        .onDisappear {
            shareTask?.cancel()
            shareTask = nil
            shareLinkTask?.cancel()
            shareLinkTask = nil
            showShare = false
            pendingShareWarning = nil
            shareItems = []
        }
        .onChange(of: store.pendingDeletion?.id) { _, _ in
            guard let pending = store.pendingDeletion else { return }
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(PendingDeletePolicy.deletedMessage(count: pending.items.count)). Double tap Undo to restore."
            )
        }
    }

    // MARK: - iPad detail column

    @ViewBuilder private var detailColumn: some View {
        if let item = openItem, visibleItems.contains(where: { $0.id == item.id }) {
            ClipDetailView(
                item: item,
                store: store,
                settings: settings,
                syncRuntime: syncRuntime,
                leaveBridge: leaveBridge,
                onCreatedCopy: handleCreatedPlainTextCopy
            )
            .id(item.id)
        } else {
            EmptyStateView(animatesIn: false) {
                Text("Select a clip")
                    .font(.yank(.headline))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func openSyncSettings() {
        syncSettingsRequest &+= 1
        showSettings = true
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { exitSelection() }
            }
            ToolbarItem(placement: .principal) {
                Text(selectedItems.isEmpty ? "Select Clips" : "\(selectedItems.count) Selected")
                    .font(.yank(.headline))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(allSelected ? "Deselect All" : "Select All") { toggleSelectAll() }
            }
            ToolbarItemGroup(placement: .bottomBar) { selectionActions }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                if !store.items.isEmpty {
                    Button("Select") { enterSelection() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if syncRuntime != nil {
                    Button {
                        libraryEditor = nil
                        showLibrary = true
                    } label: {
                        Image(systemName: "books.vertical")
                    }
                    .accessibilityLabel("Snippets and quicklinks")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    syncSettingsRequest = 0
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
            if #available(iOS 26.0, *), !store.items.isEmpty {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
            }
        }
    }

    @ViewBuilder private var selectionActions: some View {
        Button { applyPin() } label: {
            Label(selectedAllPinned ? "Unpin" : "Pin", systemImage: selectedAllPinned ? "pin.slash" : "pin")
        }.disabled(selectedItems.isEmpty)
        Spacer()
        Button { applyBookmark() } label: {
            Label(
                ClipActionCopy.bookmark(isBookmarked: selectedAllBookmarked),
                systemImage: selectedAllBookmarked ? "bookmark.slash" : "bookmark"
            )
        }.disabled(selectedItems.isEmpty)
        Spacer()
        Button { shareSelection() } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }.disabled(selectedItems.isEmpty)
        Spacer()
        Button(role: .destructive) { deleteSelection() } label: {
            Label("Delete", systemImage: "trash")
        }.disabled(selectedItems.isEmpty)
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        VStack(spacing: 0) {
            if syncPaused {
                syncPausedStrip
                Divider()
            }
            if let activeTag {
                activeTagStrip(activeTag)
                Divider()
            } else if !isSelecting, !suggestedTags.isEmpty {
                tagChoiceStrip
                Divider()
            }
            if filtered.isEmpty {
                if store.pendingDeletion != nil && visibleItems.isEmpty {
                    pendingDeleteState
                } else {
                    noMatchesState
                }
            } else {
                ScrollViewReader { proxy in
                    clipList
                        .onChange(of: spotlightScrollID) { _, id in
                            guard let id else { return }
                            Task { @MainActor in proxy.scrollTo(id, anchor: .center) }
                        }
                }
            }
        }
        .animation(IOSMotion.state(reduceMotion), value: syncPaused)
        .animation(IOSMotion.state(reduceMotion), value: activeTag)
    }

    private var clipList: some View {
        List {
            YankWordmark(
                size: IOSMetric.wordmarkLargeSize,
                dotColor: settings.theme.color,
                pulseTrigger: themePulse
            )
            .listRowInsets(EdgeInsets(top: 0, leading: IOSMetric.rowHorizontalPadding, bottom: 0, trailing: IOSMetric.rowHorizontalPadding))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { item in
                        listRow(item)
                            .id(item.id)
                            .listRowInsets(EdgeInsets())
                            .alignmentGuide(.listRowSeparatorLeading) { _ in IOSMetric.rowSeparatorLeading }
                    }
                } header: {
                    Text(section.label)
                        .font(.yank(.footnote, weight: .semibold))
                        .foregroundStyle(Color(.secondaryLabel))
                        .textCase(nil)
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(.compact)
        .animation(IOSMotion.spring(reduceMotion), value: rowOrderKey)
        .refreshable { await onRetrySync?() }
    }

    @ViewBuilder private func listRow(_ item: ClipboardItem) -> some View {
        if isSelecting {
            Button { toggle(item.id) } label: {
                HStack(spacing: Space.xs) {
                    selectionMark(item.id)
                        .padding(.leading, Space.md)
                    ClipRowView(item: item, store: store, isSelected: selection.contains(item.id))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clipAccessibility(
                label: item.accessibilityDescription(kindLabel: item.kind.label, excerpt: item.excerpt),
                isSelected: selection.contains(item.id),
                action: "Toggle selection"
            )
        } else {
            HStack(spacing: 0) {
                Button {
                    if sizeClass == .regular {
                        reveal(item)
                    } else {
                        tapCopy(item)
                    }
                } label: {
                    ClipRowView(
                        item: item,
                        store: store,
                        isPressed: pressedItemID == item.id,
                        isHighlighted: isOpen(item)
                    )
                }
                .buttonStyle(.plain)
                .clipAccessibility(
                    label: item.accessibilityDescription(kindLabel: item.kind.label, excerpt: item.excerpt),
                    isSelected: isOpen(item),
                    action: sizeClass == .regular ? "Open" : "Copy"
                )
                if sizeClass == .regular {
                    Button {
                        tapCopy(item)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .frame(minWidth: ControlTarget.touch, minHeight: ControlTarget.touch)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy")
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button { togglePin(item) } label: {
                    Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
                }
                .tint(settings.theme.foreground)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) { deleteSingle(item) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .contextMenu {
                itemMenu(item)
            } preview: {
                ClipPeekView(item: item, store: store)
            }
        }
    }

    @ViewBuilder private func itemMenu(_ item: ClipboardItem) -> some View {
        Button {
            copyClip(item)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        Button {
            togglePin(item)
        } label: {
            Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
        }
        Button {
            toggleBookmark(item)
        } label: {
            Label(
                ClipActionCopy.bookmark(isBookmarked: item.isBookmarked),
                systemImage: item.isBookmarked ? "bookmark.slash" : "bookmark"
            )
        }
        Button {
            open(item)
        } label: {
            Label("Edit", systemImage: "pencil")
        }
        Button {
            shareSingle(item)
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        if canShareLink(item) {
            Button {
                shareLink(item, choice: .oneView)
            } label: {
                Label("Share Link", systemImage: "link")
            }
            Menu {
                Button("1 day") { shareLink(item, choice: .day) }
                Button("7 days") { shareLink(item, choice: .week) }
            } label: {
                Label("Other Limits", systemImage: "clock")
            }
        }
        Divider()
        Button(role: .destructive) {
            deleteSingle(item)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private func selectionMark(_ id: UUID) -> some View {
        let on = selection.contains(id)
        return Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.system(.title3))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 28, height: ControlTarget.touch)
            .accessibilityLabel(on ? "Selected" : "Not selected")
    }

    private var suggestedTags: [String] {
        TagSuggestions.matching(searchText: query, in: store.allTags)
    }

    private func activeTagStrip(_ tag: String) -> some View {
        HStack {
            TagChip(label: tag, displayPrefix: "#", onRemove: clearTag)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .padding(.vertical, Space.sm)
    }

    private var tagChoiceStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.xs) {
                ForEach(suggestedTags, id: \.self) { tag in
                    TagChip(label: tag, displayPrefix: "#", onTap: { applyTag(tag) })
                }
            }
            .padding(.horizontal, IOSMetric.rowHorizontalPadding)
            .padding(.vertical, Space.sm)
        }
    }

    private var syncPaused: Bool {
        if case .failed = store.syncStatus { return !store.items.isEmpty }
        return false
    }

    private var syncPausedStrip: some View {
        HStack(spacing: Space.md) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Label(SyncCopy.problemHeadline, systemImage: "exclamationmark.icloud")
                    .font(.yank(.caption, weight: .semibold))
                    .foregroundStyle(.secondary)
                if case .failed(let message) = store.syncStatus {
                    Text(message)
                        .font(.yank(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let onRetrySync {
                Button(SyncCopy.tryAgain) {
                    Task { await onRetrySync() }
                }
                .font(.yank(.caption, weight: .semibold))
            }
        }
        .padding(.horizontal, IOSMetric.rowHorizontalPadding)
        .padding(.vertical, Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yankDanger.opacity(0.08))
    }

    // MARK: - Search & Tags

    private func scheduleSearch(for text: String) {
        searchDebounceTask?.cancel()
        if ClipQuery.appliesWithoutDebounce(text) {
            appliedQuery = text
            return
        }
        searchDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: ClipQuery.searchDebounce)
            guard !Task.isCancelled else { return }
            appliedQuery = text
        }
    }

    private func applyTag(_ tag: String) {
        withAnimation(IOSMotion.state(reduceMotion)) {
            activeTag = tag
            if query.hasPrefix("#") { query = "" }
        }
    }

    private func clearTag() {
        withAnimation(IOSMotion.state(reduceMotion)) { activeTag = nil }
    }

    private func applyTagSuggestion() {
        guard let tag = TagSuggestions.completion(searchText: query, in: store.allTags) else { return }
        applyTag(tag)
    }

    // MARK: - Single-item actions

    private func tapCopy(_ item: ClipboardItem) {
        withAnimation(IOSMotion.quick(reduceMotion)) { pressedItemID = item.id }
        copyClip(item)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            if pressedItemID == item.id {
                withAnimation(IOSMotion.quick(reduceMotion)) { pressedItemID = nil }
            }
        }
    }

    private func copyClip(_ item: ClipboardItem) {
        Task { @MainActor in
            let result = await store.copyToPasteboard(item)
            UIAccessibility.post(notification: .announcement, argument: result.announcement)
            if result.succeeded {
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                showCapsule(result.bannerMessage, symbol: "checkmark")
            } else {
                IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                showCapsule(result.bannerMessage, symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

    private static let capsuleDurationMilliseconds = 1_600

    private func showCapsule(_ text: String, symbol: String = "checkmark", isError: Bool = false) {
        capsuleDismissTask?.cancel()
        let next = CapsuleMessage(id: UUID(), text: text, symbol: symbol, isError: isError)
        withAnimation(IOSMotion.snappy(reduceMotion)) { capsuleMessage = next }
        capsuleDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.capsuleDurationMilliseconds))
            guard !Task.isCancelled else { return }
            if capsuleMessage?.id == next.id {
                withAnimation(IOSMotion.state(reduceMotion)) { capsuleMessage = nil }
            }
        }
    }

    private func togglePin(_ item: ClipboardItem) {
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) {
            store.togglePin(item)
        }
    }

    private func toggleBookmark(_ item: ClipboardItem) {
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) {
            store.toggleBookmark(item)
        }
    }

    private func shareSingle(_ item: ClipboardItem) {
        shareTask?.cancel()
        shareTask = Task { @MainActor in
            await presentShare(for: [item])
        }
    }

    private func presentShare(for items: [ClipboardItem]) async {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        let preparation = await store.prepareShareItems(for: items)
        IOSAppLock.shared.checkExpiry()
        guard !Task.isCancelled,
              !IOSAppLock.shared.isLocked,
              IOSAppLock.shared.lockGeneration == generation else {
            return
        }
        guard !preparation.items.isEmpty else {
            IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
            let message = items.count == 1 ? "Clip unavailable" : "Clips unavailable"
            UIAccessibility.post(notification: .announcement, argument: "Could not load clips to share")
            showCapsule(message, symbol: "exclamationmark.triangle", isError: true)
            return
        }
        shareItems = preparation.items
        if let warning = preparation.warningMessage {
            pendingShareWarning = warning
        } else {
            showShare = true
        }
    }

    private func handleCreatedPlainTextCopy(_ copy: ClipboardItem) {
        openItem = copy
        showCapsule("Saved as copy", symbol: "checkmark")
    }

    private func shareLink(_ item: ClipboardItem, choice: ClipShareChoice) {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        shareLinkTask?.cancel()
        shareLinkTask = Task { @MainActor in
            let result = await IOSClipShareAction.share(
                item,
                choice: choice,
                store: store,
                account: syncRuntime?.serverSync
            )
            guard !Task.isCancelled,
                  !IOSAppLock.shared.isLocked,
                  IOSAppLock.shared.lockGeneration == generation else {
                return
            }
            if result.copied {
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                showCapsule(result.message, symbol: "link")
            } else {
                IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                showCapsule(result.message, symbol: "exclamationmark.triangle", isError: true)
            }
            UIAccessibility.post(notification: .announcement, argument: result.message)
        }
    }

    private func deleteSingle(_ item: ClipboardItem) {
        stageDelete([item])
    }

    private func stageDelete(_ items: [ClipboardItem]) {
        guard !items.isEmpty else { return }
        IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) {
            store.delete(items)
        }
    }

    private func performUndo() {
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) { store.undoPendingDelete() }
    }

    private func commitDelete() {
        withAnimation(IOSMotion.state(reduceMotion)) { store.commitPendingDelete() }
    }

    // MARK: - Selection & navigation

    private func openRequestedClip() {
        guard !IOSAppLock.shared.isLocked,
              syncRuntime?.serverSync?.recoveryKey == nil,
              let clipID = requestedClipID, isHistoryReadable else { return }
        guard let item = visibleItems.first(where: { $0.id == clipID }) else {
            requestedClipID = nil
            return
        }
        leaveBridge.request {
            requestedClipID = nil
            searchDebounceTask?.cancel()
            query = ""
            appliedQuery = ""
            activeTag = nil
            isSelecting = false
            selection = []
            showSettings = false
            showShare = false
            spotlightScrollID = item.id
            withAnimation(IOSMotion.present(reduceMotion)) { openItem = item }
        }
    }

    private func reveal(_ item: ClipboardItem) {
        IOSMotion.selectionFeedback(enabled: settings.hapticsEnabled)
        leaveBridge.request {
            withAnimation(IOSMotion.present(reduceMotion)) { openItem = item }
        }
    }

    private func open(_ item: ClipboardItem) {
        reveal(item)
    }

    private func enterSelection() {
        IOSMotion.selectionFeedback(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.state(reduceMotion)) {
            isSelecting = true
            selection = []
        }
    }

    private func exitSelection() {
        withAnimation(IOSMotion.state(reduceMotion)) {
            isSelecting = false
            selection = []
        }
    }

    private func toggle(_ id: UUID) {
        IOSMotion.selectionFeedback(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.quick(reduceMotion)) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        }
    }

    private func toggleSelectAll() {
        IOSMotion.selectionFeedback(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.state(reduceMotion)) {
            selection = allSelected ? [] : Set(filtered.map(\.id))
        }
    }

    private func applyPin() {
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) {
            store.setPinned(!selectedAllPinned, for: selectedItems)
        }
        exitSelection()
    }

    private func applyBookmark() {
        IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
        withAnimation(IOSMotion.spring(reduceMotion)) {
            store.setBookmarked(!selectedAllBookmarked, for: selectedItems)
        }
        exitSelection()
    }

    private func deleteSelection() {
        let items = selectedItems
        exitSelection()
        stageDelete(items)
    }

    private func shareSelection() {
        let items = selectedItems
        Task { @MainActor in
            await presentShare(for: items)
        }
    }
}

private struct PlatformSearchModifier: ViewModifier {
    @Binding var query: String
    var isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            if #available(iOS 26.0, *) {
                content.searchable(text: $query, prompt: "Search")
            } else {
                content.searchable(
                    text: $query,
                    placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Search"
                )
            }
        } else {
            content
        }
    }
}
