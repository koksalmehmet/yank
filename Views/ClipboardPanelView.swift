// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

enum ClipboardPanelLayout {
    static let width: CGFloat = 400
    static let compactHeight: CGFloat = 422
    static let lockedMinHeight: CGFloat = 240
    static let tallHeight: CGFloat = 700
    static let fieldHeight: CGFloat = 36
    static let footerHeight: CGFloat = 32
    static let rowHeight: CGFloat = 34
    static let iconSize: CGFloat = 22
    static let rowThumbnailPixels = 64
    static let gridThumbnailPixels = 240
    static let gridCellHeight: CGFloat = 110
    static let gridColumns = 3
    static let compactRowLimit = 10
    static let previewWidth: CGFloat = 300
    static let gap: CGFloat = 6
    static let caretLeadingOffset: CGFloat = 8
    static let rowRadius: CGFloat = 6
    static let fieldGlyph: CGFloat = 16
    static let rowInset: CGFloat = 6
    static let keyColumnWidth: CGFloat = 39
    static let coordinateSpace = "ClipboardPanel"
}

private enum ClipboardRowMotion {
    static let dragScale: CGFloat = 1.03
    static let dragShadowOpacity = 0.22
    static let pinScale: CGFloat = 0.8
    static let pinBounce = 0.3
    static let swatchScale: CGFloat = 0.6
}

struct ClipboardPanelView: View {
    private enum FocusTarget: Hashable {
        case filter, interpret, resume, showAll, paste, actions
    }

    @Bindable var model: ClipboardPanelModel
    weak var controller: ClipboardPanelController?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focus: FocusTarget?
    @Namespace private var selectionHighlight

    private var appLock: AppLockController { AppLockController.shared }

    var body: some View {
        observingChanges(
            panel
                .frame(width: ClipboardPanelLayout.width, height: model.paneHeight)
                .coordinateSpace(name: ClipboardPanelLayout.coordinateSpace)
                .modifier(YankPanelMaterial(radius: Radius.lg, material: .popover))
                .tint(AppTheme.active.foreground)
        )
    }

    private var panel: some View {
        Group {
            if appLock.isLocked {
                VStack(spacing: 0) {
                    AppLockPromptView(
                        title: "Yank is locked",
                        isAuthenticating: appLock.isAuthenticating,
                        errorMessage: appLock.errorMessage
                    ) {
                        controller?.requestUnlock()
                    }
                    LauncherRule()
                    lockedFooter
                }
            } else {
                VStack(spacing: 0) {
                    filter
                    LauncherRule()
                    if model.smartSearch.usedLiteralFallback {
                        Text("Couldn’t interpret the search. Showing literal matches.")
                            .font(.system(size: TypeScale.control))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Space.lg)
                            .padding(.vertical, Space.xs)
                    }
                    if model.settings.capturePaused {
                        HStack {
                            Text("Capture paused").foregroundStyle(.secondary)
                            Spacer()
                            Button("Resume") { controller?.resumeCapture() }
                                .buttonStyle(.plain)
                                .focused($focus, equals: .resume)
                        }
                        .font(.system(size: TypeScale.control))
                        .padding(.horizontal, Space.lg)
                        .frame(height: ClipboardPanelLayout.footerHeight)
                        LauncherRule()
                    }
                    results
                    LauncherRule()
                    footer
                }
                .appLockReveal(sequence: appLock.unlockSequence)
            }
        }
    }

    private func observingChanges(_ content: some View) -> some View {
        content
        .onChange(of: appLock.isLocked) { _, locked in
            controller?.handleAppLockChanged(locked: locked)
            if !locked {
                Task { @MainActor in
                    await Task.yield()
                    focus = .filter
                }
            }
        }
        .onChange(of: model.focusRequest, initial: true) { _, _ in
            guard !appLock.isLocked else { return }
            Task { @MainActor in
                await Task.yield()
                focus = .filter
            }
        }
        .onChange(of: focus) { _, target in controller?.controlHasFocus = target != nil && target != .filter }
        .onChange(of: model.query) { _, _ in
            appLock.recordActivity()
            controller?.closeSwipe()
        }
        .onChange(of: model.grid) { _, _ in
            appLock.recordActivity()
            controller?.closeSwipe()
        }
        .onChange(of: model.store.changeToken) { _, _ in model.reconcile() }
        .onChange(of: model.store.pendingDeletion?.items.map(\.id)) { _, _ in model.reconcile() }
        .onChange(of: model.smartSearch.resultRevision) { _, _ in model.selectDefault() }
        .onChange(of: model.focused?.id) { _, _ in controller?.selectionChanged() }
    }

    private var lockedFooter: some View {
        HStack(spacing: Space.lg) {
            Spacer()
            Button { controller?.requestUnlock() } label: {
                HStack(spacing: Space.xs) {
                    Text("Unlock")
                    LauncherKeycaps(keys: ["↵"])
                }
            }
            .buttonStyle(.plain)
            .disabled(appLock.isAuthenticating)
        }
        .font(.system(size: TypeScale.control))
        .foregroundStyle(Color.yankTextTertiary)
        .padding(.horizontal, Space.lg)
        .frame(height: ClipboardPanelLayout.footerHeight)
    }

    private var filter: some View {
        HStack(spacing: Space.md) {
            YankBrandGlyph(size: ClipboardPanelLayout.fieldGlyph)
                .accessibilityHidden(true)
            TextField("Filter, or #tag", text: Binding(get: { model.query }, set: { model.search($0) }))
                .textFieldStyle(.plain)
                .font(.system(size: TypeScale.body))
                .focused($focus, equals: .filter)
                .accessibilityAddTraits(.isSearchField)
                .accessibilityHint(FoundationModelEnricher.isAvailable
                    ? "Use @app or #tag to filter. Press Control Return to interpret a search."
                    : "Use @app or #tag to filter.")
            if model.smartSearch.isInterpreting {
                ProgressView().controlSize(.small).accessibilityLabel("Interpreting search")
            } else if FoundationModelEnricher.isAvailable && !model.query.isEmpty {
                Button("Interpret search", action: model.interpret)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .focused($focus, equals: .interpret)
                .foregroundStyle(.secondary)
                .help("Interpret search (⌃↵)")
            }
        }
        .padding(.horizontal, Space.lg)
        .frame(height: ClipboardPanelLayout.fieldHeight)
    }

    private var results: some View {
        let rows = model.rows
        let numbers = Dictionary(uniqueKeysWithValues: model.numberedRows.enumerated().map { ($0.element.id, $0.offset + 1) })
        let capture = model.store.lastInsertedClipID
        let newestCapture = capture != model.captureAtOpen && controller?.window?.isVisible == true ? capture : nil
        return ScrollViewReader { (proxy: ScrollViewProxy) in
            ScrollView {
                if model.grid {
                    if rows.isEmpty { emptyResults }
                    else { grid(rows: rows, numbers: numbers) }
                } else {
                    LazyVStack(spacing: 0) {
                        if rows.isEmpty { emptyResults.transition(.identity) }
                        ForEach(Array(rows.enumerated()), id: \.element.id) { entry in
                            if startsClipGroup(rows, at: entry.offset) {
                                LauncherRule()
                                    .padding(.horizontal, ClipboardPanelLayout.rowInset)
                                    .padding(.vertical, Space.xxs)
                                    .transition(.identity)
                            }
                            selectable(entry.element, number: numbers[entry.element.id], tiled: false)
                                .transition(captureTransition(for: entry.element, newestCapture: newestCapture))
                        }
                    }
                    .padding(.horizontal, rows.isEmpty ? 0 : ClipboardPanelLayout.rowInset)
                    .padding(.vertical, rows.isEmpty ? 0 : Space.xs)
                    .animation(newestCapture == nil ? nil : YankMotion.state(reduceMotion), value: newestCapture)
                }
            }
            .scrollIndicators(.never)
            .animation(YankMotion.quick(reduceMotion), value: model.store.expiringClipRevision)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(ClipboardPanelLayout.coordinateSpace))
            } action: { rect in
                controller?.resultsViewport = rect
            }
            .animation(YankMotion.state(reduceMotion), value: model.focusedID)
            .onChange(of: model.focused?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: model.focusRequest) { _, _ in
                if let id = model.focused?.id { proxy.scrollTo(id) }
            }
        }
    }

    private var emptyResults: some View {
        Text(emptyResultsMessage)
            .font(.system(size: TypeScale.body))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: ClipboardPanelLayout.rowHeight)
    }

    private var emptyResultsMessage: String {
        if model.smartSearch.isInterpreting { return "Interpreting search…" }
        if model.smartSearch.results?.isEmpty == true, !model.smartSearch.usedLiteralFallback { return "No clips found for “\(model.query)” using Smart Search." }
        if !model.query.isEmpty { return "No matches for “\(model.query)”" }
        return model.grid ? "Copy an image to see it here." : "Copy something to see it here."
    }

    private func captureTransition(for row: ClipboardPanelRow, newestCapture: UUID?, tiled: Bool = false) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let isNew = newestCapture.map { row.id == .clip($0) } ?? false
        let insertion: AnyTransition = isNew ? .offset(y: -ClipboardPanelLayout.rowHeight).combined(with: .opacity) : .identity
        guard row.clip?.expiration != nil else { return .asymmetric(insertion: insertion, removal: .identity) }
        let height = tiled ? ClipboardPanelLayout.gridCellHeight : ClipboardPanelLayout.rowHeight
        let removal = AnyTransition.modifier(active: ExpiringClipExit(height: height, fraction: 0),
                                             identity: ExpiringClipExit(height: height, fraction: 1))
        return .asymmetric(insertion: insertion, removal: removal)
    }

    private func startsClipGroup(_ rows: [ClipboardPanelRow], at index: Int) -> Bool {
        guard index > 0, let item = rows[index].clip else { return false }
        guard let previous = rows[index - 1].clip else { return true }
        return previous.isPinned && !item.isPinned
    }

    private func grid(rows: [ClipboardPanelRow], numbers: [ClipboardPanelRow.ID: Int]) -> some View {
        let pinned = rows.filter { $0.clip?.isPinned == true }
        let unpinned = rows.filter { $0.clip?.isPinned != true }
        return VStack(spacing: Space.xs) {
            imageGrid(pinned, numbers: numbers)
            if !pinned.isEmpty && !unpinned.isEmpty { LauncherRule() }
            imageGrid(unpinned, numbers: numbers)
        }
        .padding(ClipboardPanelLayout.rowInset)
    }

    private func imageGrid(_ rows: [ClipboardPanelRow], numbers: [ClipboardPanelRow.ID: Int]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Space.xs),
                                 count: ClipboardPanelLayout.gridColumns), spacing: Space.xs) {
            ForEach(rows) { row in
                selectable(row, number: numbers[row.id], tiled: true)
                    .transition(captureTransition(for: row, newestCapture: nil, tiled: true))
            }
        }
    }

    private func selectable(_ row: ClipboardPanelRow, number: Int?, tiled: Bool) -> some View {
        Group {
            if let expiration = row.clip?.expiration {
                TimelineView(.periodic(from: expiration.beginsAt, by: 1)) { context in
                    selectable(row, number: number, tiled: tiled, at: context.date)
                }
            } else {
                selectable(row, number: number, tiled: tiled, at: .now)
            }
        }
    }

    private func selectable(_ row: ClipboardPanelRow, number: Int?, tiled: Bool, at date: Date) -> some View {
        let focused = model.focusedID == row.id
        let selected = row.clip.map { model.selection.selectedIDs.contains($0.id) } ?? focused
        let reveal = model.swipeReveal.flatMap { row.id == .clip($0.id) && !tiled ? $0 : nil }
        let offset = reduceMotion ? 0 : reveal?.offset ?? 0
        let content = rowBody(row, number: number, tiled: tiled)
            .clipShape(.rect(cornerRadius: ClipboardPanelLayout.rowRadius))
        .background {
            if focused {
                RoundedRectangle(cornerRadius: ClipboardPanelLayout.rowRadius)
                    .fill(AppTheme.active.color.opacity(LauncherLayout.selectionOpacity))
                    .strokeBorder(AppTheme.active.foreground, lineWidth: Stroke.focusRing)
                    .matchedGeometryEffect(id: "focusedClip", in: selectionHighlight)
                    .transition(.identity)
            } else if selected {
                RoundedRectangle(cornerRadius: ClipboardPanelLayout.rowRadius)
                    .fill(Color.yankMultiSelect)
            }
        }
        .overlay {
            if tiled && (selected || focused) {
                RoundedRectangle(cornerRadius: ClipboardPanelLayout.rowRadius)
                    .strokeBorder(AppTheme.active.foreground, lineWidth: Hairline.width)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .overlay {
            ClickDetector { (flags: NSEvent.ModifierFlags, count: Int) in
                controller?.closeSwipe()
                let modifiers = ClipClickModifiers(hasCommand: flags.hasCommand, hasShift: flags.hasShift)
                switch ClipClickPolicy.action(for: modifiers, clickCount: count,
                                              singleClickPastes: model.settings.clickToPasteInQuickViews) {
                case .paste: controller?.paste(row)
                case .selectSingle, .toggleSelection, .extendSelection: model.select(row, modifiers: flags)
                }
            }
        }
        .contextMenu {
            ForEach(controller?.actions(for: row) ?? []) { action in
                Button(action.title, role: action.destructive ? .destructive : nil, action: action.run)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.title)
        .accessibilityValue(accessibilityDetails(for: row, number: number, at: date))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { controller?.paste(row) }
        .accessibilityAction(named: "Actions") {
            model.select(row)
            controller?.toggleActions()
        }

        return Group {
            if let item = row.clip, item.expiration == nil {
                draggable(content, row: row, item: item, number: number, tiled: tiled)
            } else {
                content
            }
        }
        .offset(x: offset)
        .overlay {
            if let item = row.clip, let reveal, !reduceMotion || !reveal.isTracking {
                swipeAction(for: item, reveal: reveal)
                    .transition(.identity)
            }
        }
        .clipped()
        .animation(YankMotion.quick(reduceMotion), value: reveal?.isTracking)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(ClipboardPanelLayout.coordinateSpace))
        } action: { rect in
            controller?.trackRow(row.id, rect: rect)
        }
        .onDisappear { controller?.forgetRow(row.id) }
        .id(row.id)
    }

    @ViewBuilder
    private func rowBody(_ row: ClipboardPanelRow, number: Int?, tiled: Bool) -> some View {
        if tiled, let item = row.clip {
            ZStack(alignment: .bottomTrailing) {
                ClipThumbnail(item: item, store: model.store, maxPixel: ClipboardPanelLayout.gridThumbnailPixels)
                    .frame(height: ClipboardPanelLayout.gridCellHeight)
                    .frame(maxWidth: .infinity)
                    .clipped()
                if let expiration = item.expiration {
                    ExpiringClipRing(expiration: expiration)
                        .padding(Space.xs)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if let number {
                    LauncherKeycaps(keys: ["⌘", "\(number)"])
                        .padding(Space.xxs)
                        .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
                        .padding(Space.xs)
                }
            }
        } else {
            rowLabel(row, number: number)
        }
    }

    @ViewBuilder
    private func draggable<Content: View>(_ content: Content, row: ClipboardPanelRow, item: ClipboardItem,
                                          number: Int?, tiled: Bool) -> some View {
        if reduceMotion {
            content.onDrag { dragProvider(for: item) }
        } else {
            content.onDrag { dragProvider(for: item) } preview: {
                let rowWidth = ClipboardPanelLayout.width - 2 * ClipboardPanelLayout.rowInset
                let columns = CGFloat(ClipboardPanelLayout.gridColumns)
                let width = tiled ? (rowWidth - (columns - 1) * Space.xs) / columns : rowWidth
                rowBody(row, number: number, tiled: tiled)
                    .environment(\.rendersCopySnapshot, true)
                    .frame(width: width)
                    .background(Color.yankRaised, in: .rect(cornerRadius: ClipboardPanelLayout.rowRadius))
                    .clipShape(.rect(cornerRadius: ClipboardPanelLayout.rowRadius))
                    .scaleEffect(ClipboardRowMotion.dragScale)
                    .shadow(color: .black.opacity(ClipboardRowMotion.dragShadowOpacity), radius: Space.xs, y: Space.xxs)
                    .padding(Space.lg)
            }
        }
    }

    private func dragProvider(for item: ClipboardItem) -> NSItemProvider {
        controller?.closeSwipe()
        return controller?.dragProvider(for: item) ?? NSItemProvider()
    }

    @ViewBuilder
    private func swipeAction(for item: ClipboardItem, reveal: ClipboardPanelSwipeReveal) -> some View {
        if let action = ClipboardPanelSwipe.Action(offset: reveal.offset) {
            let deleting = action == .delete
            let title = deleting ? "Delete" : item.expiration != nil ? "Keep" : ClipActionCopy.pin(isPinned: item.isPinned)
            let symbol = deleting ? "trash" : item.isPinned ? "pin.slash" : "pin"
            let width = reduceMotion ? ClipboardPanelSwipe.revealWidth : abs(reveal.offset)
            let onTrailingEdge = deleting == (layoutDirection == .leftToRight)
            Button {
                controller?.runSwipe(action, id: item.id)
            } label: {
                Label(title, systemImage: symbol)
                    .font(.system(size: TypeScale.control, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize()
                    .frame(width: ClipboardPanelSwipe.revealWidth)
                    .frame(width: width, height: ClipboardPanelLayout.rowHeight)
                    .opacity(min(1, width / ClipboardPanelSwipe.revealWidth))
                    .background(deleting ? Color.yankDynamic(light: YankInk.danger.light, dark: YankInk.danger.light)
                                         : Color.yankDynamic(light: YankInk.bookmarkFill.light, dark: YankInk.bookmarkFill.dark))
                    .clipShape(.rect(cornerRadius: ClipboardPanelLayout.rowRadius))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: onTrailingEdge ? .trailing : .leading)
            .allowsHitTesting(!reveal.isTracking)
            .accessibilityHidden(reveal.isTracking)
        }
    }

    private func accessibilityDetails(for row: ClipboardPanelRow, number: Int?, at date: Date) -> String {
        var details: [String]
        switch row {
        case let .clip(item):
            details = [item.kind.label, item.relativeAge]
            if let expiration = item.expiration {
                let seconds = max(0, Int(ceil(expiration.endsAt.timeIntervalSince(date))))
                details.append("Expires in \(seconds) \(seconds == 1 ? "second" : "seconds")")
            }
            if item.isPinned { details.append("Pinned") }
            if item.isBookmarked { details.append("Bookmarked") }
        case .snippet:
            details = ["Snippet"]
        case let .value(value):
            details = [value.kind]
        }
        if let number { details.append("Command \(number)") }
        return details.joined(separator: ", ")
    }

    private func rowLabel(_ row: ClipboardPanelRow, number: Int?) -> some View {
        HStack(spacing: Space.md) {
            ClipboardPanelIcon(row: row, store: model.store)
                .frame(width: ClipboardPanelLayout.iconSize, height: ClipboardPanelLayout.iconSize)
                .overlay {
                    if let expiration = row.clip?.expiration { ExpiringClipRing(expiration: expiration) }
                }
                .accessibilityHidden(true)
            Text(row.title)
                .foregroundStyle(.primary)
                .font(.system(size: TypeScale.body, design: row.clip?.kind.isCode == true ? .monospaced : .default))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let item = row.clip {
                if item.isBookmarked { Image(systemName: "bookmark.fill").foregroundStyle(Color.yankBookmark) }
                pin(isPinned: item.isPinned)
                if !item.isPinned || number != nil {
                    Text(item.relativeAge)
                        .monospacedDigit()
                        .help(item.timestamp.formatted(date: .abbreviated, time: .shortened))
                }
            }
            if let number {
                LauncherKeycaps(keys: ["⌘", "\(number)"])
                    .frame(minWidth: ClipboardPanelLayout.keyColumnWidth, alignment: .trailing)
            }
        }
        .font(.system(size: TypeScale.control))
        .foregroundStyle(.secondary)
        .padding(.horizontal, ClipboardPanelLayout.rowInset)
        .frame(height: ClipboardPanelLayout.rowHeight)
    }

    private func pin(isPinned: Bool) -> some View {
        Group {
            if isPinned {
                Image(systemName: "pin")
                    .transition(.asymmetric(
                        insertion: .offset(y: -Space.sm).combined(with: .scale(scale: ClipboardRowMotion.pinScale))
                            .combined(with: .opacity),
                        removal: .identity
                    ))
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: MotionDuration.navigation, bounce: ClipboardRowMotion.pinBounce),
                   value: isPinned)
    }

    private var footer: some View {
        let privateClip = model.focused?.clip.flatMap { $0.expiration == nil ? nil : $0 }
        return HStack(spacing: Space.xl) {
            if !model.tall && model.rows.count > ClipboardPanelLayout.compactRowLimit {
                Button { controller?.expand() } label: {
                    hint("Show all", ["⌘", "O"])
                }
                .buttonStyle(.plain)
                .focused($focus, equals: .showAll)
            }
            Spacer()
            Button { controller?.pasteSelection() } label: {
                hint(model.selectedClips.count > 1 ? "Paste \(model.selectedClips.count)" : "Paste", ["↵"])
            }
            .buttonStyle(.plain)
            .focused($focus, equals: .paste)
            .disabled(model.focused == nil)
            Button {
                if let privateClip { controller?.keep(privateClip) }
                else { controller?.toggleActions() }
            } label: {
                hint(privateClip == nil ? "Actions" : "Keep", ["⌘", "K"])
            }
            .buttonStyle(.plain)
            .focused($focus, equals: .actions)
            .disabled(model.focused == nil)
        }
        .font(.system(size: TypeScale.control))
        .foregroundStyle(.secondary)
        .padding(.horizontal, Space.lg)
        .frame(height: ClipboardPanelLayout.footerHeight)
    }

    private func hint(_ title: String, _ keys: [String]) -> some View {
        HStack(spacing: Space.sm) {
            Text(title)
            LauncherKeycaps(keys: keys)
        }
    }
}

private nonisolated struct ExpiringClipExit: ViewModifier, Animatable {
    let height: CGFloat
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func body(content: Content) -> some View {
        content.frame(height: max(0, height * fraction), alignment: .top)
            .clipped()
            .opacity(fraction)
    }
}

private struct ExpiringClipRing: View {
    let expiration: ClipExpiration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let tick: TimeInterval = 0.1
    private static let lineWidth: CGFloat = 1.5

    var body: some View {
        TimelineView(.periodic(from: expiration.beginsAt, by: reduceMotion ? 1 : Self.tick)) { context in
            Circle()
                .trim(from: 0, to: expiration.remainingFraction(at: context.date))
                .stroke(Color.yankBookmark, style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: ClipboardPanelLayout.iconSize, height: ClipboardPanelLayout.iconSize)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct ClipboardPanelIcon: View {
    let row: ClipboardPanelRow
    let store: ClipboardStore
    var maxPixel = ClipboardPanelLayout.rowThumbnailPixels

    var body: some View {
        Group {
            switch row {
            case let .clip(item):
                clipIcon(item)
            case .snippet:
                glyph("text.quote")
            case let .value(value):
                glyph(value.kind == "Date" ? "calendar" : "equal")
            }
        }
    }

    @ViewBuilder private func clipIcon(_ item: ClipboardItem) -> some View {
        switch item.kind {
        case .image:
            ClipThumbnail(item: item, store: store, maxPixel: maxPixel)
                .frame(width: ClipboardPanelLayout.iconSize, height: ClipboardPanelLayout.iconSize)
                .clipShape(.rect(cornerRadius: Radius.xs))
        case let .color(color, _):
            ClipboardPanelSwatch(color: color)
        case .link:
            glyph("globe")
        default:
            if let app = item.sourceApp, let icon = ClipboardSourceIcons.shared.icon(named: app) {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                glyph(item.kind.glyph)
            }
        }
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: TypeScale.title))
            .foregroundStyle(.secondary)
    }
}

private struct ClipboardPanelSwatch: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rendersCopySnapshot) private var isSnapshot
    @State private var appeared = false

    var body: some View {
        let fullyVisible = appeared || isSnapshot || reduceMotion
        RoundedRectangle(cornerRadius: Radius.xs).fill(color)
            .overlay { RoundedRectangle(cornerRadius: Radius.xs).strokeBorder(Color.yankHairline, lineWidth: Hairline.width) }
            .scaleEffect(fullyVisible ? 1 : ClipboardRowMotion.swatchScale)
            .opacity(fullyVisible ? 1 : 0)
            .animation(YankMotion.state(reduceMotion), value: appeared)
            .task {
                guard !isSnapshot && !reduceMotion else { return }
                await Task.yield()
                if !Task.isCancelled { appeared = true }
            }
            .onDisappear { appeared = false }
    }
}

@MainActor
private final class ClipboardSourceIcons {
    static let shared = ClipboardSourceIcons()
    private let icons = NSCache<NSString, NSImage>()

    func icon(named name: String) -> NSImage? {
        if let icon = icons.object(forKey: name as NSString) { return icon }
        let workspace = NSWorkspace.shared
        if let icon = workspace.runningApplications.first(where: { $0.localizedName == name })?.icon {
            icons.setObject(icon, forKey: name as NSString)
            return icon
        }
        guard !name.contains("/") else { return nil }
        let url = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name).appendingPathExtension("app") }
            .first { (url: URL) -> Bool in FileManager.default.fileExists(atPath: url.path) }
        guard let url else { return nil }
        let icon = workspace.icon(forFile: url.path)
        icons.setObject(icon, forKey: name as NSString)
        return icon
    }
}
