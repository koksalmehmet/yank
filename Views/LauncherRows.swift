// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Carbon.HIToolbox
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct LauncherRow: View {
    let item: LauncherItem
    let store: ClipboardStore
    let status: String?
    let number: Int?
    let shortcut: String?
    let selected: Bool
    /// The primary action named on the selected row, for example "Paste".
    let hint: String?
    let selectionHighlight: Namespace.ID?
    let showsKind: Bool
    var historyCloud: Binding<Bool>? = nil
    var historyHiddenNote: String? = nil
    var isWorking = false
    /// Where this clip falls in a paste of several clips, or nil when it is not selected.
    var markedOrder: Int? = nil
    let onRun: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.keycapFeedback) private var feedback
    @State private var commandHeld = false

    private var isCalculation: Bool {
        if case .calculation = item.icon { return true }
        return false
    }

    private var isCode: Bool {
        if case let .clip(clip) = item.content { return clip.kind.isCode }
        return false
    }

    private var titleFont: Font {
        if isCode { return .system(size: TypeScale.body, design: .monospaced) }
        let font = Font.yankBody()
        return isCalculation ? font.monospacedDigit() : font
    }

    var body: some View {
        VStack(spacing: Space.xxs) {
            resultButton
            if isHistoryAnswer, let historyCloud {
                HStack(spacing: Space.sm) {
                    if let historyHiddenNote { metadata(historyHiddenNote) }
                    Toggle("Send to your AI service", isOn: historyCloud)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.system(size: TypeScale.control))
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, Space.md)
                .padding(.bottom, Space.xs)
            }
        }
        .onReceive(feedback?.events.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { event in
            if case let .modifiers(modifiers) = event { commandHeld = modifiers.contains("⌘") }
        }
    }

    private var resultButton: some View {
        Button(action: onRun) {
            HStack(spacing: LauncherLayout.rowGap) {
                LauncherRowIcon(item: item, store: store, foreground: selected ? .yankInk : .yankTextTertiary)
                    .frame(width: LauncherLayout.iconSize, height: LauncherLayout.iconSize)
                    .accessibilityHidden(true)
                titleLabel
                if let shortcut { LauncherKeycaps(keys: [shortcut], onSelectedRow: selected) }
                trailing
                if let markedOrder { orderBadge(markedOrder) }
                if selected, let hint { actionHint(hint) }
            }
            .foregroundStyle(selected ? Color.yankInk : .yankText)
            .padding(.horizontal, LauncherLayout.rowGap)
            .frame(height: isHistoryAnswer ? LauncherLayout.rowHeight * 2 : LauncherLayout.rowHeight)
            .background {
                if selected {
                    let highlight = Capsule().fill(Color.yankHighlight)
                    if let selectionHighlight {
                        highlight.matchedGeometryEffect(id: Self.highlightID, in: selectionHighlight)
                            .transition(.identity)
                    } else {
                        highlight
                    }
                } else if markedOrder != nil {
                    Capsule().fill(Color.yankTint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var trailing: some View {
        if isWorking {
            ProgressView().controlSize(.small).accessibilityLabel("Working")
        } else if let number, commandHeld {
            LauncherKeycaps(keys: ["⌘", String(number)], onSelectedRow: selected)
        } else if case .webSearch = item.content {
            EmptyView()
        } else if case let .runningTimer(timer) = item.content {
            TimelineView(.periodic(from: .now, by: 1)) { _ in metadata(timer.timeLeft) }
        } else if let keyword = item.keyword {
            metadata(";\(keyword)", monospaced: true)
        } else if let detail = item.command.subtitle ?? (showsKind ? item.kind : nil) {
            metadata(detail)
        }
    }

    private func orderBadge(_ order: Int) -> some View {
        Text(String(order))
            .font(.yankBody(TypeScale.caption, weight: .semibold))
            .foregroundStyle(Color.yankInk)
            .frame(minWidth: Space.xl, minHeight: Space.xl)
            .background(Color.yankHighlight, in: Circle())
            .accessibilityLabel("Selected, number \(order)")
    }

    private func actionHint(_ title: String) -> some View {
        HStack(spacing: Space.xs) {
            Text(title)
                .font(.yankBody(weight: .bold))
                .lineLimit(1)
            LauncherKeycaps(keys: [item.takesQuery ? "⇥" : "↵"], highlighted: true)
        }
        .padding(.leading, Space.md)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.yankInk.opacity(0.2)).frame(width: Hairline.width)
        }
        .accessibilityElement(children: .combine)
    }

    private var isHistoryAnswer: Bool {
        if case .historyAnswer = item.content { return true }
        return false
    }

    private var titleLabel: some View {
        let title = if case let .historyAnswer(text) = item.content, status == nil, !text.isEmpty {
            text
        } else {
            status ?? item.command.title
        }
        return Text(title)
            .font(titleFont)
            .contentTransition(isCalculation && !reduceMotion ? .numericText() : .identity)
            .animation(isCalculation ? YankMotion.quick(reduceMotion) : nil, value: item.command.title)
            .lineLimit(isHistoryAnswer ? 3 : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
    }

    private static let highlightID = "launcherSelection"

    private func metadata(_ text: String, monospaced: Bool = false) -> some View {
        Text(text)
            .font(monospaced ? .system(size: TypeScale.caption, design: .monospaced) : .yankBody(TypeScale.caption))
            .foregroundStyle(selected ? Color.yankInk : .yankTextTertiary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: LauncherLayout.queryTokenMaxWidth, alignment: .trailing)
            .fixedSize(horizontal: true, vertical: false)
    }
}

struct LauncherRowIcon: View {
    let item: LauncherItem
    let store: ClipboardStore
    var foreground = Color.yankTextTertiary

    var body: some View {
        switch item.content {
        case let .clip(clip):
            clipIcon(clip)
        case let .saved(saved) where saved.kind == .link:
            if let url = LauncherQuicklink.url(address: saved.content, query: saved.takesQuery ? "search" : nil),
               let icon = LauncherSiteIcons.shared.icon(for: url) {
                workspaceIcon(icon)
            } else {
                glyph("link")
            }
        case let .webSearch(url):
            if let icon = LauncherSiteIcons.shared.icon(for: url) {
                workspaceIcon(icon)
            } else if let browser = NSWorkspace.shared.urlForApplication(toOpen: url) {
                workspaceIcon(NSWorkspace.shared.icon(forFile: browser.path))
            } else {
                glyph("globe")
            }
        default:
            switch item.icon {
            case let .application(url?), let .file(url):
                workspaceIcon(NSWorkspace.shared.icon(forFile: url.path))
            case .application(nil): glyph("app")
            case .calculation: glyph("equal")
            case let .symbol(symbol): glyph(symbol)
            case .none: glyph("link")
            #if DEBUG
            case .pdf: workspaceIcon(NSWorkspace.shared.icon(for: .pdf))
            #endif
            }
        }
    }

    @ViewBuilder private func clipIcon(_ clip: ClipboardItem) -> some View {
        if clip.type == .image {
            ClipThumbnail(item: clip, store: store, contentMode: .fit, maxPixel: 240)
                .clipShape(RoundedRectangle(cornerRadius: Radius.xs))
        } else if case let .color(color, _) = clip.kind {
            RoundedRectangle(cornerRadius: Radius.xs).fill(color)
                .overlay { RoundedRectangle(cornerRadius: Radius.xs).strokeBorder(Color.yankHairline, lineWidth: Hairline.width) }
        } else {
            glyph(clip.kind.glyph)
        }
    }

    private func workspaceIcon(_ image: NSImage) -> some View {
        Image(nsImage: image).resizable().scaledToFit()
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: LauncherLayout.glyphSize))
            .foregroundStyle(foreground)
    }
}

@MainActor
final class KeycapFeedback {
    enum Event {
        case modifiers(Set<String>)
        case shortcut(Set<String>)
    }

    let events = PassthroughSubject<Event, Never>()

    func press(_ keys: Set<String>) { events.send(.shortcut(Set(keys.map(Self.normalized)))) }

    nonisolated static func normalized(_ key: String) -> String {
        switch key {
        case "Esc": "⎋"
        case "Tab": "⇥"
        case "↩", "⌤": "↵"
        default: key
        }
    }

    func note(_ event: NSEvent) {
        let flags = event.modifierFlags
        var modifiers = Set<String>()
        if flags.contains(.control) { modifiers.insert("⌃") }
        if flags.contains(.option) { modifiers.insert("⌥") }
        if flags.contains(.shift) { modifiers.insert("⇧") }
        if flags.contains(.command) { modifiers.insert("⌘") }
        if event.type == .flagsChanged {
            events.send(.modifiers(modifiers))
        } else if event.type == .keyDown, !event.isARepeat, let key = Self.key(for: event) {
            modifiers.insert(key)
            events.send(.shortcut(modifiers))
        }
    }

    private static func key(for event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: "↵"
        case kVK_Escape: "⎋"
        case kVK_Tab: "⇥"
        case kVK_Delete: "⌫"
        case kVK_ForwardDelete: "⌦"
        case kVK_Space: "Space"
        case kVK_UpArrow: "↑"
        case kVK_DownArrow: "↓"
        case kVK_LeftArrow: "←"
        case kVK_RightArrow: "→"
        case kVK_Home: "↖"
        case kVK_End: "↘"
        case kVK_PageUp: "⇞"
        case kVK_PageDown: "⇟"
        case _ where keyCodeNames[event.keyCode].map({ $0.count > 1 && $0.hasPrefix("F") }) == true:
            keyCodeNames[event.keyCode]
        default: event.charactersIgnoringModifiers?.uppercased()
        }
    }
}

extension EnvironmentValues {
    @Entry var keycapFeedback: KeycapFeedback? = nil
}

struct LauncherKeycaps: View {
    let keys: [String]
    var dark = false
    var held: Set<String> = []
    var large = false
    var highlighted = false
    var onSelectedRow = false

    private static let largeHeight: CGFloat = 34
    private static let pressedScale: CGFloat = 0.92
    private static let pressedShade = 0.12
    private static let selectedFillOpacity = 0.12
    private static let modifiers = Set(["⌘", "⌥", "⇧", "⌃"])

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.keycapFeedback) private var feedback
    @State private var heldModifiers: Set<String> = []
    @State private var pressRequest: Int?

    private var chord: Set<String> {
        Set(keys.flatMap { key in
            let modifiers = key.prefix(while: { Self.modifiers.contains(String($0)) })
            let main = key.dropFirst(modifiers.count)
            return modifiers.map(String.init) + (main.isEmpty ? [] : [KeycapFeedback.normalized(String(main))])
        })
    }

    private var foreground: Color {
        if onSelectedRow { return .yankInk }
        if highlighted { return .yankHighlight }
        return dark ? .yankSand : .yankText
    }

    private var fill: Color {
        if onSelectedRow { return .yankInk.opacity(Self.selectedFillOpacity) }
        if highlighted { return .yankInk }
        return dark ? .yankWhiteWash : .yankSubtleFill
    }

    var body: some View {
        HStack(spacing: Space.xxs) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                let pressed = held.contains(key) || (!reduceMotion && (heldModifiers.contains(key) || pressRequest != nil))
                Text(key)
                    .font(.yankBody(large ? TypeScale.stat : TypeScale.caption, weight: .bold))
                    .foregroundStyle(foreground)
                    .lineLimit(1)
                    .padding(.horizontal, large ? Space.md : Space.sm)
                    .frame(minWidth: LauncherLayout.keycapHeight,
                           minHeight: large ? Self.largeHeight : LauncherLayout.keycapHeight)
                    .background {
                        shape.fill(held.contains(key) ? AppTheme.active.selectionFill : fill)
                            .overlay { shape.fill(Color.black.opacity(pressed ? Self.pressedShade : 0)) }
                    }

                    .scaleEffect(pressed && !reduceMotion ? Self.pressedScale : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: MotionDuration.instant), value: pressed)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(keys.joined(separator: " "))
        .onReceive(feedback?.events.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { event in
            guard !reduceMotion else { return }
            switch event {
            case let .modifiers(modifiers):
                let matching = modifiers.intersection(keys)
                if matching != heldModifiers { heldModifiers = matching }
            case let .shortcut(keys) where keys == chord:
                pressRequest = (pressRequest ?? 0) &+ 1
            case .shortcut: break
            }
        }
        .task(id: pressRequest) {
            guard pressRequest != nil else { return }
            do {
                try await Task.sleep(for: .seconds(MotionDuration.instant))
                if !Task.isCancelled { pressRequest = nil }
            } catch is CancellationError {
                return
            } catch {
                pressRequest = nil
                Log.app.warning("Could not reset shortcut feedback.")
            }
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.xs) }
}

struct LauncherGlyph: View {
    let name: String
    var size = IconSize.launcherGlyph

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size))
            .foregroundStyle(Color.yankTextTertiary)
            .frame(width: IconSize.launcherGlyph, height: IconSize.launcherGlyph)
    }
}

struct LauncherActionsPopover: View {
    @Bindable var model: LauncherModel
    let item: LauncherItem
    let onRun: (LauncherCommand.Action) -> Void
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search actions", text: Binding(get: { model.actionQuery }, set: { model.searchActions($0) }))
                .textFieldStyle(.plain)
                .font(.system(size: TypeScale.body))
                .focused($searchFocused)
                .accessibilityAddTraits(.isSearchField)
                .padding(.horizontal, Space.lg)
                .frame(height: LauncherLayout.actionFieldHeight)
            LauncherRule()
            let actions = model.filteredActions
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if actions.isEmpty {
                            Text("No matches")
                                .foregroundStyle(Color.yankTextTertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.md)
                                .frame(height: LauncherLayout.actionHeight)
                        }
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                            if startsGroup(action, at: index) {
                                LauncherRule().padding(.horizontal, Space.md).padding(.vertical, Space.xs)
                            }
                            row(action, selected: index == model.selection.actionIndex)
                                .id(action.id)
                        }
                    }
                    .padding(Space.xs)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selectedAction?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
        .font(.system(size: TypeScale.body))
        .frame(width: LauncherLayout.actionWidth, height: height)
        .modifier(YankPanelMaterial(radius: Radius.lg))
        .task {
            await Task.yield()
            searchFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Actions")
    }

    private var height: CGFloat {
        let actions = model.selectedActions
        let dividers = actions.enumerated().filter { startsGroup($0.element, at: $0.offset) }.count
        let rows = min(LauncherLayout.actionVisibleLimit, max(1, actions.count))
        return LauncherLayout.actionFieldHeight + Hairline.width + 2 * Space.xs
            + CGFloat(rows) * LauncherLayout.actionHeight + CGFloat(dividers) * (2 * Space.xs + Hairline.width)
    }

    private func startsGroup(_ action: LauncherCommand.Action, at index: Int) -> Bool {
        index > 0 && model.actionQuery.isEmpty
            && (action == .save || action == LauncherAIRewrite.fix.action || action == .delete || action == .trashFile)
    }

    private func row(_ action: LauncherCommand.Action, selected: Bool) -> some View {
        let destructive = action == .delete || action == .trashFile || action == .forceQuit
        let keys: [String]
        if action == item.command.defaultAction {
            keys = ["↵"]
        } else if item.canCopyWithReturn(inSelectionMode: model.isInSelectionMode), action == .copy {
            keys = ["⌘", "↵"]
        } else {
            keys = action.keyHint.map { $0.map(String.init) } ?? []
        }
        return Button(role: destructive ? .destructive : nil) {
            onRun(action)
        } label: {
            HStack(spacing: Space.md) {
                Image(systemName: symbol(for: action))
                    .frame(width: TypeScale.title)
                    .accessibilityHidden(true)
                Text(action.title).lineLimit(1)
                Spacer(minLength: 0)
                if !keys.isEmpty {
                    Text(keys.joined())
                        .font(.yankBody(TypeScale.caption))
                        .foregroundStyle(selected ? Color.yankInk : Color.secondary)
                }
            }
            .padding(.horizontal, Space.md)
            .frame(height: LauncherLayout.actionHeight)
            .foregroundStyle(selected ? Color.yankInk : Color.primary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: LauncherLayout.actionRadius).fill(Color.yankHighlight)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func symbol(for action: LauncherCommand.Action) -> String {
        switch action {
        case .open: "arrow.up.right.square"
        case LauncherAction.showInFinder.commandAction: "folder"
        case LauncherAction.copyPath.commandAction, .copy: "document.on.document"
        case .delete, .trashFile: "trash"
        case .paste: "clipboard"
        case .pastePlain: "text.alignleft"
        case .save: "square.and.arrow.down"
        case .edit: "pencil"
        default: "arrow.right"
        }
    }
}

@MainActor
final class LauncherSiteIcons {
    static let shared = LauncherSiteIcons()
    private static let maxBytes = 65_536
    private let icons = NSCache<NSURL, NSImage>()
    private var loading: Set<URL> = []
    private let session = URLSession(configuration: .ephemeral)

    private init() {
        icons.countLimit = 100
    }

    func icon(for url: URL) -> NSImage? {
        guard let address = faviconAddress(for: url) else { return nil }
        return icons.object(forKey: address as NSURL)
    }

    func loadAfterOpening(_ url: URL) {
        guard let address = faviconAddress(for: url),
              icons.object(forKey: address as NSURL) == nil, loading.insert(address).inserted else { return }
        Task {
            defer { loading.remove(address) }
            do {
                let (bytes, response) = try await session.bytes(from: address)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < Self.maxBytes else { return }
                    data.append(byte)
                }
                if let icon = NSImage(data: data) { icons.setObject(icon, forKey: address as NSURL) }
            } catch is CancellationError {
                return
            } catch {
                Log.app.debug("Could not load the icon for an opened quicklink.")
            }
        }
    }

    private func faviconAddress(for url: URL) -> URL? {
        guard url.scheme == "https", let host = url.host, url.user == nil, url.password == nil else { return nil }
        var address = URLComponents()
        address.scheme = "https"
        address.host = host
        address.port = url.port
        address.path = "/favicon.ico"
        return address.url
    }
}

struct LauncherPlanCard: View {
    private enum Control: Hashable { case back, run, undo, close, makeTool, fix, skip, resume, cancel }
    private static let failureAnchor = "planFailure"

    let plan: YankPlanPresentation
    let maxHeight: CGFloat
    let canUndo: Bool
    let undoing: Bool
    var tokenMeter: LauncherTokenMeterInput?
    var hiddenCount = 0
    let onRun: () -> Void
    let onBack: () -> Void
    let onUndo: @MainActor () async -> [String]
    let onClose: () -> Void
    let onMakeTool: () -> Void
    let onCancel: () -> Void
    var onResume: () -> Void = {}
    var onSkip: () -> Void = {}
    var onApplyEdits: ([String: String]) -> String? = { _ in nil }

    @FocusState private var focus: Control?
    @State private var undoProblems: [String] = []
    @State private var undoFinished = false
    @State private var fixing = false
    @State private var drafts: [YankPlanField] = []
    @State private var fixError: String?

    private func stepNeedsApproval(_ step: YankPlanStep) -> Bool {
        plan.isAgentApproval ? step.id.needsAgentApproval : step.action.effect.needsApproval
    }

    private var requiresApproval: Bool { plan.steps.contains(where: stepNeedsApproval) }

    private var backControl: Control? {
        switch plan.phase {
        case .planning, .invalid, .review: .back
        case let .running(index): index < plan.steps.count ? .cancel : nil
        case .failed, .cancelled: .close
        }
    }

    private var focusTarget: Control? {
        if case let .invalid(_, offerTool) = plan.phase, offerTool { return .makeTool }
        return backControl
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(plan.request)
                    .font(.yankBody(TypeScale.input))
                    .lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                if let tokenMeter {
                    HStack(spacing: Space.md) {
                        LauncherTokenMeter(input: tokenMeter)
                        LauncherHiddenLabel(count: hiddenCount)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)

            LauncherRule()

            ScrollViewReader { proxy in
                ViewThatFits(in: .vertical) {
                    contents.fixedSize(horizontal: false, vertical: true)
                    ScrollView { contents }
                }
                .frame(maxHeight: maxHeight)
                .onChange(of: runningStep) { _, current in
                    if let current { proxy.scrollTo(current) }
                }
                .onChange(of: backControl) { _, control in
                    if control == .close, case let .failed(index, _) = plan.phase { proxy.scrollTo(index) }
                }
                .onChange(of: undoProblems) { _, _ in proxy.scrollTo(Self.failureAnchor, anchor: .bottom) }
                .onChange(of: undoFinished) { _, _ in proxy.scrollTo(Self.failureAnchor, anchor: .bottom) }
            }

            if backControl != nil {
                LauncherRule()
                controls
            }
        }
        .defaultFocus($focus, focusTarget)
        .onChange(of: focusTarget, initial: true) { _, control in focus = control }
    }

    private var runningStep: Int? {
        if case let .running(index) = plan.phase, !plan.steps.isEmpty {
            return min(index, plan.steps.count - 1)
        }
        return nil
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            switch plan.phase {
            case .planning:
                HStack(spacing: Space.sm) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Planning…")
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            case let .invalid(message, _):
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Couldn’t plan that").fontWeight(.semibold)
                    problem(message)
                }
            case .review, .running, .failed, .cancelled:
                if case .review = plan.phase {
                    Text("Plan")
                        .font(.yankBody(TypeScale.body, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(Array(plan.steps.enumerated()), id: \.offset) { index, step in
                    row(step, at: index)
                        .id(index)
                }
                if case .review = plan.phase, plan.steps.contains(where: { $0.action.effect == .changes }) {
                    Text("Undo moves them back.")
                        .font(.yankBody(TypeScale.control))
                        .foregroundStyle(Color.yankTextTertiary)
                }
                if backControl == .close {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        if undoFinished {
                            Label("Undid reversible steps", systemImage: "checkmark.circle")
                                .foregroundStyle(Color.yankSuccess)
                        }
                        ForEach(Array(undoProblems.enumerated()), id: \.offset) { _, error in
                            problem(error)
                        }
                    }
                    .id(Self.failureAnchor)
                }
            }
        }
        .font(.system(size: TypeScale.body))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.md)
    }

    private func row(_ step: YankPlanStep, at index: Int) -> some View {
        HStack(alignment: .top, spacing: Space.sm) {
            Text("\(index + 1).")
                .monospacedDigit()
                .foregroundStyle(Color.yankTextTertiary)
            Image(systemName: step.action.icon)
                .frame(width: Space.xl)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(step.action.title)
                    .font(.yankBody(TypeScale.body, weight: .semibold))
                Text(step.sentence)
                ForEach(Array(step.details.enumerated()), id: \.offset) { _, detail in
                    Text(detail)
                        .font(.yankBody(TypeScale.control))
                        .foregroundStyle(Color.yankTextTertiary)
                }
                if case let .failed(current, message) = plan.phase, current == index {
                    Text(message).foregroundStyle(Color.yankDanger)
                    if fixing {
                        ForEach(drafts.indices, id: \.self) { field in
                            if drafts[field].editable {
                                TextField(drafts[field].label, text: $drafts[field].text, axis: .vertical)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: TypeScale.control))
                            } else {
                                Text(drafts[field].text)
                                    .font(.yankBody(TypeScale.control))
                                    .foregroundStyle(Color.yankTextTertiary)
                            }
                        }
                        if let fixError {
                            Text(fixError).foregroundStyle(Color.yankDanger)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            stepStatus(step, at: index)
        }
        .padding(.vertical, Space.xs)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func stepStatus(_ step: YankPlanStep, at index: Int) -> some View {
        switch plan.phase {
        case let .running(current) where index < current:
            LauncherPlanTick()
        case let .cancelled(current) where index < current && !plan.wasUndone,
             let .failed(current, _) where index < current && !plan.wasUndone:
            LauncherPlanTick()
        case let .running(current) where index == current:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Running")
        case let .failed(current, _) where index == current:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color.yankDanger)
                .accessibilityLabel("Failed")
        case .review:
            Text(plan.isAgentApproval ? (stepNeedsApproval(step) ? "Needs OK" : "Reads") : step.action.effect.tag)
                .font(.yankBody(TypeScale.control))
                .foregroundStyle(Color.yankTextTertiary)
        default:
            EmptyView()
        }
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .foregroundStyle(Color.yankDanger)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var controls: some View {
        HStack(spacing: Space.md) {
            switch plan.phase {
            case .planning, .invalid, .review:
                Button(plan.isAgentApproval ? "Decline" : "Cancel", action: onBack).focused($focus, equals: .back)
                Spacer(minLength: 0)
                if case .review = plan.phase {
                    Button(plan.isAgentApproval && requiresApproval ? "Allow and run" : "Run", action: onRun)
                        .buttonStyle(YankButtonStyle(role: .primary))
                        .focused($focus, equals: .run)
                        .accessibilityHint(plan.steps.filter(stepNeedsApproval)
                            .map { $0.action.title }.joined(separator: ", "))
                        .onKeyPress(.return, phases: .down) { _ in
                            guard focus == .run else { return .ignored }
                            onRun()
                            return .handled
                        }
                }
                if case let .invalid(_, offerTool) = plan.phase, offerTool {
                    Button("Make a tool…", action: onMakeTool)
                        .buttonStyle(YankButtonStyle(role: .primary))
                        .focused($focus, equals: .makeTool)
                        .onKeyPress(.return, phases: .down) { _ in
                            guard focus == .makeTool else { return .ignored }
                            onMakeTool()
                            return .handled
                        }
                }
            case .failed, .cancelled:
                Button("Close", action: onClose)
                    .focused($focus, equals: .close)
                    .disabled(undoing)
                Spacer(minLength: 0)
                if case .cancelled = plan.phase {
                    Text("Plan stopped").foregroundStyle(.secondary)
                }
                if undoing {
                    ProgressView().controlSize(.small).accessibilityLabel("Undoing")
                }
                if canUndo, !fixing {
                    Button("Undo what ran") {
                        Task {
                            undoProblems = await onUndo()
                            undoFinished = undoProblems.isEmpty
                            if undoFinished { focus = .close }
                        }
                    }
                        .focused($focus, equals: .undo)
                        .disabled(undoing)
                }
                if case let .failed(index, _) = plan.phase,
                   !plan.isAgentApproval, !plan.wasUndone, !plan.cancellationRequested {
                    Button("Skip", action: onSkip)
                        .focused($focus, equals: .skip)
                        .disabled(undoing)
                    Button(fixing ? "Continue" : "Fix and continue") {
                        if fixing {
                            let edits = Dictionary(uniqueKeysWithValues: drafts.filter(\.editable).map { ($0.id, $0.text) })
                            if let error = onApplyEdits(edits) {
                                fixError = error
                            } else {
                                fixError = nil
                                fixing = false
                                onResume()
                            }
                        } else if plan.steps.indices.contains(index) {
                            drafts = plan.steps[index].editableFields(paths: YankPlanFiles())
                            fixError = nil
                            fixing = true
                            focus = .resume
                        }
                    }
                    .buttonStyle(YankButtonStyle(role: .primary))
                    .focused($focus, equals: fixing ? .resume : .fix)
                    .disabled(undoing)
                }
            case .running:
                Text(plan.cancellationRequested ? "Stopping after this step…" : "The current step will finish.")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel)
                    .focused($focus, equals: .cancel)
                    .disabled(plan.cancellationRequested)
            }
        }
        .controlSize(.small)
        .frame(height: LauncherLayout.footerHeight)
        .padding(.horizontal, Space.xl)
    }
}

private extension YankActionEffect {
    var tag: String {
        switch self {
        case .reads: "Reads"
        case .changes: "Changes files"
        case .sends: "Sends"
        }
    }
}

private struct LauncherPlanTick: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: Space.xs, y: Space.sm))
            path.addLine(to: CGPoint(x: Space.sm, y: Space.md))
            path.addLine(to: CGPoint(x: Space.lg, y: Space.xs))
        }
        .trim(from: 0, to: reduceMotion || drawn ? 1 : 0)
        .stroke(Color.yankSuccess, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        .frame(width: Space.xl, height: Space.lg)
        .accessibilityLabel("Completed")
        .onAppear {
            withAnimation(YankMotion.quick(reduceMotion)) { drawn = true }
        }
    }
}
