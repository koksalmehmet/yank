// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit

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

enum ClipsTab: Hashable {
    case recent
    case saved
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var searchTextSize = TypeScale.body
    @State var tab = ClipsTab.recent
    @State var query = ""
    @State var appliedQuery = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var searchFocused = false
    @State private var addition: IOSAddition?
    @State private var readAloud = IOSReadAloud()
    @State private var syncSettingsRequest = 0

    @State private var editor: SavedDraft?
    @State private var highlightedID: UUID?
    @State private var shareLinkTask: Task<Void, Never>?

    @State private var pressedItemID: UUID?
    @State private var capsuleMessage: CapsuleMessage?
    @State private var capsuleDismissTask: Task<Void, Never>?

    private static let capsuleDurationMilliseconds = 1_600
    private static let highlightDurationMilliseconds = 2_000

    private struct CapsuleMessage: Equatable {
        let id: UUID
        let text: String
        let symbol: String
        let isError: Bool
    }

    private var filtered: [ClipboardItem] {
        store.filteredItems(search: appliedQuery, activeTag: nil)
            .sorted { $0.timestamp > $1.timestamp }
    }

    /// The newest clip another device sent, when it is also the newest clip of all.
    private var incoming: ClipboardItem? {
        guard appliedQuery.isEmpty, let newest = filtered.first,
              !newest.deviceOrigin.isEmpty, newest.deviceOrigin != DeviceIdentity.current else { return nil }
        return newest
    }

    private var sections: [ClipSection] {
        let rest = incoming.map { top in filtered.filter { $0.id != top.id } } ?? filtered
        var order: [String] = []
        var groups: [String: [ClipboardItem]] = [:]
        for item in rest {
            let label = item.dayGroupLabel(asOf: Date())
            if groups[label] == nil { order.append(label) }
            groups[label, default: []].append(item)
        }
        return order.map { ClipSection(label: $0, items: groups[$0] ?? []) }
    }

    private var searchEnabled: Bool { !store.items.isEmpty || tab == .saved }

    private var isHistoryReadable: Bool {
        store.hasLoaded && !store.isAwaitingFirstUnlock && !store.storageUnavailable
    }

    private var visibleItems: [ClipboardItem] {
        PendingDeletePolicy.visibleItems(store.items, pending: store.pendingDeletion)
    }

    private func canShareLink(_ item: ClipboardItem) -> Bool {
        guard !item.isTruncated,
              settings.syncRoute == .yourServer,
              let account = syncRuntime?.serverSync else { return false }
        return account.canShare(item)
    }

    var body: some View {
        NavigationStack {
            browse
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
        VStack(spacing: 0) {
            segments
            tabContent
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
            if searchEnabled {
                searchField
            }
        }
        .background(Color.yankSurface.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if let capsuleMessage {
                FeedbackCapsule(
                    message: capsuleMessage.text,
                    symbol: capsuleMessage.symbol,
                    isError: capsuleMessage.isError
                )
                .id(capsuleMessage.id)
                .padding(.bottom, Space.xl)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.90).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .animation(IOSMotion.snappy(reduceMotion), value: capsuleMessage)
        .animation(IOSMotion.state(reduceMotion), value: isAwaitingFirstSync)
        .animation(IOSMotion.state(reduceMotion), value: firstSyncFailureMessage)
        .animation(IOSMotion.state(reduceMotion), value: store.storageUnavailable)
        .animation(IOSMotion.state(reduceMotion), value: tab)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { header }
        .toolbarBackground(Color.yankGround, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .onChange(of: query) { _, newValue in scheduleSearch(for: newValue) }
        .onChange(of: libraryRequest) { _, request in
            guard request != 0, syncRuntime != nil else { return }
            tab = .saved
            editor = libraryMakesSnippet ? SavedDraft() : nil
        }
        .sheet(item: $editor) { draft in
            if let library = syncRuntime?.library {
                NavigationStack { IOSLauncherLibraryEditor(draft: draft, store: library) }
                    .presentationDetents([.large])
            }
        }
        .onChange(of: requestedClipID) { openRequestedClip() }
        .onChange(of: isHistoryReadable) { openRequestedClip() }
        .onChange(of: syncRuntime?.serverSync?.inboxArrivalPulse) { oldValue, newValue in
            guard let oldValue, let newValue, newValue > oldValue else { return }
            IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
            showCapsule("Arrived", symbol: "tray.and.arrow.down")
        }
        .onAppear { openRequestedClip() }
        .onChange(of: opensSyncSettings, initial: true) { _, open in
            if open { openSyncSettings() }
        }
        .onChange(of: syncRuntime?.serverSync?.recoveryKey?.accountID, initial: true) { _, key in
            if key != nil { openSyncSettings() }
            else { openRequestedClip() }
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
        .modifier(IOSAdditionsModifier(
            addition: $addition, history: store, saved: syncRuntime?.saved, meeting: syncRuntime?.meeting, calls: syncRuntime?.calls,
            typingRuntime: syncRuntime,
            announce: { showCapsule($0, symbol: $1 ? "exclamationmark.triangle" : "checkmark", isError: $1) }
        ))
        .sheet(isPresented: $showSettings) {
            SettingsView(
                store: store,
                settings: settings,
                syncRuntime: syncRuntime,
                syncSettingsRequest: syncSettingsRequest,
                onDevicesChanged: { showCapsule($0, symbol: "checkmark", isError: false) }
            )
            .tint(settings.theme.foreground)
        }
        .onDisappear {
            shareLinkTask?.cancel()
            shareLinkTask = nil
        }
        .onChange(of: store.pendingDeletion?.id) { _, _ in
            guard let pending = store.pendingDeletion else { return }
            UIAccessibility.post(
                notification: .announcement,
                argument: "\(IOSDeletedClipWords.message(for: pending.items)). Double tap Undo to restore."
            )
        }
    }

    private func openSyncSettings() {
        syncSettingsRequest &+= 1
        showSettings = true
    }

    @ToolbarContentBuilder private var header: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            YankWordmark()
                .accessibilityAddTraits(.isHeader)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            IOSAddMenu(addition: $addition,
                       canTypeOnComputer: settings.syncRoute == .yourServer && !(syncRuntime?.serverSync?.computers.isEmpty ?? true))
            Button {
                syncSettingsRequest = 0
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .yankHeaderButton()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
        }
    }

    private var segments: some View {
        HistorySegments(selection: $tab)
            .frame(height: YankTile.smallSize)
            .padding(Space.xs)
            .background(Color.yankWhiteWash, in: Capsule())
            .padding(Space.xl)
            .background {
                UnevenRoundedRectangle(bottomLeadingRadius: Radius.block, bottomTrailingRadius: Radius.block)
                    .fill(Color.yankGround)
            }
    }

    private var searchField: some View {
        HistorySearchBar(query: $query, isEditing: $searchFocused)
            .padding(.horizontal, Space.md)
            .frame(height: max(ControlTarget.touch + Space.xs, searchTextSize + Space.xl * 2))
            .background(Color.yankRaised, in: Capsule())
            .overlay {
                Capsule().strokeBorder(searchFocused ? Color.yankHighlight : .yankControlBorder,
                                       lineWidth: searchFocused ? Stroke.focusRing : 1)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            .background(Color.yankSurface)
    }

    // MARK: - Content

    @ViewBuilder private var tabContent: some View {
        switch tab {
        case .recent:
            recentContent
        case .saved:
            if let library = syncRuntime?.library, let saved = syncRuntime?.saved, let notices = syncRuntime?.notices {
                SavedListView(
                    library: library,
                    saved: saved,
                    notices: notices,
                    settings: settings,
                    history: store,
                    query: appliedQuery,
                    filesStayLocal: settings.syncRoute != .yourServer,
                    typingRuntime: syncRuntime,
            announce: { showCapsule($0, symbol: $1 ? "exclamationmark.triangle" : "checkmark", isError: $1) },
                    editor: $editor
                )
            } else {
                Spacer()
            }
        }
    }

    @ViewBuilder private var recentContent: some View {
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
        } else if filtered.isEmpty {
            if store.pendingDeletion != nil && visibleItems.isEmpty {
                pendingDeleteState
            } else {
                noMatchesState
            }
        } else {
            ScrollViewReader { proxy in
                clipList
                    .onChange(of: highlightedID) { _, id in
                        guard let id else { return }
                        Task { @MainActor in proxy.scrollTo(id, anchor: .center) }
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let pending = store.pendingDeletion {
                    UndoDeleteBanner(message: IOSDeletedClipWords.message(for: pending.items)) {
                        performUndo()
                    } onDismiss: {
                        commitDelete()
                    }
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private var clipList: some View {
        List {
            if let incoming {
                IncomingClipBanner(item: incoming) { copyClip(incoming) }
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: Space.xs, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { item in
                        listRow(item)
                            .id(item.id)
                            .listRowInsets(EdgeInsets())
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                            .listRowBackground(rowBackground(for: item, in: section))
                            .listRowSeparatorTint(.yankHairline)
                    }
                } header: {
                    Text(section.label)
                        .yankSectionLabel()
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, Space.xl, for: .scrollContent)
        .listSectionSpacing(.compact)
        .animation(IOSMotion.spring(reduceMotion), value: filtered.map(\.id))
        .refreshable { await onRetrySync?() }
    }

    private func rowBackground(for item: ClipboardItem, in section: ClipSection) -> some View {
        let top = item.id == section.items.first?.id ? Radius.card : 0
        let bottom = item.id == section.items.last?.id ? Radius.card : 0
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom, topTrailingRadius: top
        )
        .fill(Color.yankRaised)
    }

    private func listRow(_ item: ClipboardItem) -> some View {
        Button { tapCopy(item) } label: {
            ClipRowView(
                item: item,
                store: store,
                isPressed: pressedItemID == item.id,
                isHighlighted: highlightedID == item.id
            )
        }
        .buttonStyle(.plain)
        .clipAccessibility(
            label: item.accessibilityDescription(kindLabel: item.kind.label, excerpt: item.excerpt),
            isSelected: false,
            action: "Copy"
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) { stageDelete([item]) } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .contextMenu {
            itemMenu(item)
        } preview: {
            ClipPeekView(item: item, store: store)
        }
    }

    @ViewBuilder private func itemMenu(_ item: ClipboardItem) -> some View {
        Button {
            copyClip(item)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        if syncRuntime != nil {
            Button {
                saveClip(item)
            } label: {
                Label("Save", systemImage: "bookmark")
            }
        }
        if canShareLink(item) {
            Button {
                shareLink(item)
            } label: {
                Label("Share link", systemImage: "square.and.arrow.up")
            }
        }
        if let text = item.snippetClipboardText {
            Button {
                toggleReadAloud(text)
            } label: {
                Label(readAloud.state == .idle ? "Read aloud" : "Stop reading", systemImage: "speaker.wave.2")
            }
        }
        if let text = item.snippetClipboardText, text.unicodeScalars.count <= Notice.maxTypedTextCharacters, let runtime = syncRuntime {
            ForEach(runtime.serverSync?.computers ?? [], id: \.id) { computer in
                Button {
                    sendClip(text, to: computer, using: runtime)
                } label: {
                    Label("Send to \(computer.name.value)", systemImage: "arrow.up.forward.app")
                }
            }
        }
        Divider()
        Button(role: .destructive) {
            stageDelete([item])
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    // MARK: - Search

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

    private func toggleReadAloud(_ text: String) {
        if readAloud.state == .idle {
            readAloud.play(ReaderText(text).paragraphs.flatMap(\.sentences), from: 0) { _ in }
        } else {
            readAloud.stop()
        }
    }

    private func sendClip(_ text: String, to computer: SyncDeviceRecord, using runtime: IOSAppRuntime) {
        Task {
            if await runtime.send(text, to: computer) != .failed {
                IOSMotion.lightImpact(enabled: settings.hapticsEnabled)
                showCapsule("Sent to \(computer.name.value)", symbol: "arrow.up.forward.app")
            } else {
                IOSMotion.warningFeedback(enabled: settings.hapticsEnabled)
                showCapsule("Yank couldn’t send this.", symbol: "exclamationmark.triangle", isError: true)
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

    private func saveClip(_ item: ClipboardItem) {
        guard let saved = syncRuntime?.saved, !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        Task { @MainActor in
            let saver = IOSPageSaver(store: saved)
            do {
                if item.type == .image, let data = await store.imagePNGData(for: item) {
                    guard !IOSAppLock.shared.isLocked, generation == IOSAppLock.shared.lockGeneration else { return }
                    try await saver.saveImage(data)
                } else if let text = await store.fullText(for: item) {
                    guard !IOSAppLock.shared.isLocked, generation == IOSAppLock.shared.lockGeneration else { return }
                    try await saver.saveText(text)
                } else {
                    throw IOSPageSaveError.unavailable
                }
                showCapsule("Saved", symbol: "bookmark")
            } catch {
                clipStoreLog.error("Could not save a clip.")
                showCapsule("Yank couldn’t save this clip.", symbol: "exclamationmark.triangle", isError: true)
            }
        }
    }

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

    private func shareLink(_ item: ClipboardItem) {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        shareLinkTask?.cancel()
        shareLinkTask = Task { @MainActor in
            let result = await IOSClipShareAction.share(
                item,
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

    // MARK: - Opening a clip by link

    /// A clip opened from the keyboard or a link: show it in Recent and mark it for a moment.
    private func openRequestedClip() {
        guard !IOSAppLock.shared.isLocked,
              syncRuntime?.serverSync?.recoveryKey == nil,
              let clipID = requestedClipID, isHistoryReadable else { return }
        requestedClipID = nil
        guard visibleItems.contains(where: { $0.id == clipID }) else { return }
        searchDebounceTask?.cancel()
        query = ""
        appliedQuery = ""
        showSettings = false
        tab = .recent
        highlightedID = clipID
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Self.highlightDurationMilliseconds))
            if highlightedID == clipID { highlightedID = nil }
        }
    }
}

/// The newest clip from another device, with one tap to copy it.
private struct IncomingClipBanner: View {
    let item: ClipboardItem
    let onCopy: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: Space.lg) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("From \(item.deviceName ?? "another device") · \(item.relativeAge)")
                    .font(.yank(.footnote))
                    .foregroundStyle(Color.yankTextTertiary)
                Text(item.kind.isLink ? (item.textContent ?? item.excerpt) : item.excerpt)
                    .font(.yank(.body, weight: .bold))
                    .foregroundStyle(Color.yankText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy", action: onCopy)
                .buttonStyle(YankButtonStyle(role: .highlight))
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.lg + Space.xxs)
        .yankCard()
        .accessibilityElement(children: .contain)
    }
}

private struct HistorySearchBar: UIViewRepresentable {
    @Binding var query: String
    @Binding var isEditing: Bool

    func makeUIView(context: Context) -> UISearchBar {
        let title = String(localized: "Search")
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = title
        bar.returnKeyType = .search
        bar.tintColor = .yankText
        bar.setSearchFieldBackgroundImage(UIImage(), for: .normal)
        bar.delegate = context.coordinator

        let field = bar.searchTextField
        field.textColor = .yankText
        field.tintColor = .yankHighlight
        field.attributedPlaceholder = NSAttributedString(
            string: title, attributes: [.foregroundColor: UIColor.yankSecondary]
        )
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: YankTypeface.body.uiKit(TypeScale.body))
        field.adjustsFontForContentSizeCategory = true
        field.clearButtonMode = .always
        field.accessibilityLabel = title
        field.accessibilityTraits.insert(.searchField)
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.view = self
        if (bar.text ?? "") != query { bar.text = query }
    }

    func makeCoordinator() -> Coordinator { Coordinator(view: self) }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var view: HistorySearchBar

        init(view: HistorySearchBar) {
            self.view = view
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            view.isEditing = true
            searchBar.showsCancelButton = true
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            view.isEditing = false
            searchBar.showsCancelButton = false
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            view.query = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
        }

        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            searchBar.text = ""
            view.query = ""
            searchBar.searchTextField.resignFirstResponder()
        }
    }
}

private struct HistorySegments: UIViewRepresentable {
    @Binding var selection: ClipsTab

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: ["Recent", "Saved"])
        control.accessibilityLabel = "Show"
        control.applyYankStyle()
        control.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (control: UISegmentedControl, _) in
            control.applyYankStyle()
        }
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            selection = control.selectedSegmentIndex == 0 ? .recent : .saved
        }, for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        control.selectedSegmentIndex = selection == .recent ? 0 : 1
    }
}
