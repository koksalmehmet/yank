// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI
import QuickLookThumbnailing

struct LauncherView: View {
    @Bindable var model: LauncherModel
    let store: ClipboardStore
    let onRun: (LauncherItem, LauncherCommand.Action) -> Void
    let onRunSelected: () -> Void
    let onResize: (CGFloat) -> Void
    let onResultsViewport: (CGRect) -> Void
    let onResultsAtTop: (Bool) -> Void
    let onSelectionChange: () -> Void
    let onAnchor: (CGRect) -> Void
    let onRowFrame: (LauncherCommand.ID, CGRect?) -> Void
    let onActionsChange: () -> Void
    let onFileDropFailure: (String) -> Void
    let onTranslated: @MainActor @Sendable () -> Void
    let onReplaceTone: () -> Void
    let onCopyTone: () -> Void
    let onCopyAgentAnswer: (String) -> Void
    let onRunDoPlan: () -> Void
    let onCloseDoPlan: () -> Void
    let onMakeTool: () -> Void
    let onResumeDoPlan: () -> Void
    let onSkipDoPlan: () -> Void
    let onDoPlanFrame: (CGRect) -> Void

    @FocusState private var focusedSearchRequest: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionHighlight
    @State private var revealedRequest: Int?

    var body: some View {
        observingRefreshes(observingSelection(observingFocus(
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: onResize)
                .coordinateSpace(name: LauncherLayout.coordinateSpace)
                .background {
                    if #available(macOS 15.0, *), let request = model.translationRequest {
                        LauncherTranslationTask(model: model, request: request, onTranslated: onTranslated).id(request.id)
                    }
                }
                .modifier(YankPanelMaterial(radius: Radius.launcherWindow))
                .frame(maxHeight: .infinity, alignment: .top)
                .font(.yankBody())
                .foregroundStyle(Color.yankText)
                .tint(Color.yankText)
                .defaultFocus($focusedSearchRequest, model.isOpen ? model.openRequest : nil)
        )))
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let meetings = model.meetingPanel, model.meetingIsVisible {
                MeetingLiveView(recorder: meetings.recorder, stop: meetings.toggle,
                                height: min(model.maxContentHeight, LauncherLayout.editorHeight))
            } else if let panel = model.savedPanel, let reader = panel.model {
                panel.reader(for: reader, height: min(model.maxContentHeight, LauncherLayout.editorHeight))
                    .id(reader.record.id)
            } else if let plan = model.doPlan {
                planCard(plan)
            } else if let tone = model.toneCard {
                toneCard(tone)
            } else if let open = model.draft {
                draftEditor(open)
            } else if let answer = model.agentAnswer {
                LauncherAgentCardView(answer: answer, maxHeight: model.maxContentHeight,
                                      onCopy: onCopyAgentAnswer, onAskAgain: model.askAgain,
                                      onReview: { model.beginDoPlan(proposal: $0) })
            } else {
                searchField
                results
                    .appLockReveal(sequence: AppLockController.shared.unlockSequence)
                .task(id: model.openRequest) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    revealedRequest = model.openRequest
                }
            }
            if model.doPlan == nil, !model.meetingIsVisible, model.savedPanel?.model == nil, showsFooter {
                VStack(spacing: 0) {
                    LauncherRule()
                    footer
                }
                .transition(.opacity)
            }
        }
        .sheet(isPresented: Binding(get: { model.savedPanel?.showsVoiceMemo == true },
                                    set: { model.savedPanel?.showsVoiceMemo = $0 })) {
            if let panel = model.savedPanel { panel.voiceRecorder() }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !AppLockController.shared.isLocked, !files.isEmpty, let drop = model.dropFileClips else { return false }
            Task {
                let result = await drop(files)
                if result.failed {
                    onFileDropFailure(result.added ? "Couldn’t add some files" : "Couldn’t add the dropped files")
                }
            }
            return true
        }
    }

    @ViewBuilder
    private func planCard(_ plan: YankPlanPresentation) -> some View {
        LauncherPlanCard(plan: plan, maxHeight: model.maxContentHeight,
                         canUndo: model.canUndoFailedDoPlan, undoing: model.doPlanUndoing,
                         tokenMeter: model.planMeter, hiddenCount: model.planHiddenCount,
                         onRun: onRunDoPlan,
                         onBack: {
                             if plan.isAgentApproval {
                                 onCloseDoPlan()
                             } else {
                                 _ = model.dismissDoPlan()
                             }
                         },
                         onUndo: { await model.undoFailedDoPlan() }, onClose: onCloseDoPlan,
                         onMakeTool: onMakeTool, onCancel: model.cancelRunningDoPlan,
                         onResume: onResumeDoPlan, onSkip: onSkipDoPlan,
                         onApplyEdits: { model.applyFailedStepEdits($0) })
            .onGeometryChange(for: CGRect.self, of: {
                $0.frame(in: .named(LauncherLayout.coordinateSpace))
            }, action: onDoPlanFrame)
    }

    @ViewBuilder
    private func toneCard(_ tone: ToneCardState) -> some View {
        LauncherToneCardView(
            state: tone, maxHeight: model.maxContentHeight
        ) { selected in
            model.selectTone(selected)
        }
    }

    @ViewBuilder

    @ViewBuilder
    private func draftEditor(_ open: LauncherLibraryDraft) -> some View {
        if open.kind == .text, AppLockController.shared.isLocked {
            AppLockPromptView(
                title: "Unlock to edit snippet",
                isAuthenticating: AppLockController.shared.isAuthenticating,
                errorMessage: AppLockController.shared.errorMessage
            ) {
                Task { await AppLockController.shared.unlock(reason: "unlock your snippets") }
            }
            .frame(height: min(model.maxContentHeight, LauncherLayout.editorHeight))
        } else {
            let draft = Binding(
                get: { model.draft ?? open },
                set: { if model.draft != nil { model.draft = $0 } }
            )
            LauncherEditor(draft: draft, validationError: model.editorError,
                           canWrite: model.canWriteDraft, saveFailed: model.draftSaveFailed,
                           availableLibraries: model.availableSharedLibraries)
                .frame(height: min(model.maxContentHeight, LauncherLayout.editorHeight))
                .appLockReveal(sequence: AppLockController.shared.unlockSequence)
        }
    }

    private func observingFocus(_ view: some View) -> some View {
        view
        .onChange(of: model.openRequest, initial: true) { _, request in
            guard model.isOpen, model.draft == nil, model.toneCard == nil else { return }
            focusedSearchRequest = request
        }
        .onChange(of: model.isOpen) { _, isOpen in
            if !isOpen { focusedSearchRequest = nil }
        }
        .onChange(of: model.doPlan != nil) { _, hasPlan in
            if hasPlan { focusedSearchRequest = nil } else { focusSearch() }
        }
        .onChange(of: model.toneCard != nil) { _, hasTone in
            if hasTone { focusedSearchRequest = nil } else { focusSearch() }
        }
        .onChange(of: model.agentAnswer != nil) { _, hasAnswer in
            if hasAnswer { focusedSearchRequest = nil } else { focusSearch() }
        }
        .onChange(of: model.savedPanel?.model?.record.id) { _, reader in
            if reader != nil { focusedSearchRequest = nil } else { focusSearch() }
        }
        .onChange(of: model.draft != nil) { _, hasDraft in
            if !hasDraft { focusSearch() }
        }
        .onChange(of: model.selection.actionIndex != nil) { _, actionsOpen in
            onActionsChange()
            if !actionsOpen { focusSearch() }
        }
    }

    private func observingSelection(_ view: some View) -> some View {
        view
        .onChange(of: model.selectedItem?.id) { _, _ in
            onSelectionChange()
            onActionsChange()
        }
    }

    private func observingRefreshes(_ view: some View) -> some View {
        view
        .onChange(of: model.queryLink?.id) { focusSearch() }
        .onChange(of: model.clipChangeToken) { model.refreshClips() }
        .onChange(of: model.clipSources) { model.refreshClips() }
        .onChange(of: model.pendingClipDeletion) { model.refreshClips() }
        .onChange(of: AppLockController.shared.isLocked) { _, locked in
            model.handleAppLockChanged(locked: locked)
        }
    }

    private func focusSearch() {
        guard model.isOpen else { return }
        let request = model.openRequest
        focusedSearchRequest = nil
        Task { @MainActor in
            await Task.yield()
            guard model.isOpen, model.openRequest == request,
                  model.draft == nil, model.doPlan == nil, model.toneCard == nil,
                  model.selection.actionIndex == nil else { return }
            focusedSearchRequest = request
        }
    }

    private var searchField: some View {
        let sourceSelection = model.sourceSelectionPreview
        let placeholder = if let fill = model.fill {
            "Fill “\(fill.currentName)”"
        } else if sourceSelection != nil {
            "Filter actions"
        } else if model.pickingForgetMemoryApp {
            "Filter apps"
        } else if model.queryLink != nil {
            "Query"
        } else {
            "Search"
        }
        return HStack(spacing: Space.lg) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: LauncherLayout.fieldType))
                .foregroundStyle(Color.yankSand)
                .accessibilityHidden(true)
            if let link = model.queryLink {
                searchPill(link.name)
            }
            if let fill = model.fill {
                searchPill(fill.saved.name)
            }
            if let sourceSelection {
                searchPill("Selection", preview: sourceSelection)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Selection")
                    .accessibilityValue(sourceSelection)
                    .transition(reduceMotion ? .identity : .scale(scale: LauncherLayout.selectionPillOpeningScale, anchor: .leading)
                        .combined(with: .offset(x: -Space.md)).combined(with: .opacity))
            }
            TextField(placeholder, text: searchText,
                      prompt: Text(placeholder).foregroundStyle(Color.yankSand.opacity(0.62)))
                .textFieldStyle(.plain)
                .font(.yankBody(LauncherLayout.fieldType))
                .foregroundStyle(Color.yankSand)
                .tint(Color.yankHighlight)
                .focused($focusedSearchRequest, equals: model.openRequest)
                .accessibilityAddTraits(.isSearchField)
            YankBrandGlyph()
        }
        .padding(.leading, Space.xxl + Space.xxs)
        .padding(.trailing, Space.md + Space.xxs)
        .frame(height: LauncherLayout.searchBlockHeight)
        .background(Color.yankGround, in: RoundedRectangle(cornerRadius: Radius.identity))
        .padding([.top, .horizontal], Space.md)
        .animation(reduceMotion ? nil : .spring(duration: LauncherLayout.transitionDuration), value: sourceSelection)
    }

    private var searchText: Binding<String> {
        if model.fill != nil { return $model.fillText }
        return model.queryLink == nil ? $model.query : $model.linkQuery
    }

    private func searchPill(_ label: String, preview: String? = nil) -> some View {
        HStack(spacing: Space.sm) {
            Text(label).layoutPriority(1)
            if let preview {
                Text(preview).foregroundStyle(Color.yankSand.opacity(0.62))
            }
        }
            .font(.yankBody(weight: .bold))
            .lineLimit(1)
            .frame(maxWidth: LauncherLayout.queryTokenMaxWidth)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
            .foregroundStyle(Color.yankSand)
            .background(Color.yankWhiteWash, in: Capsule())
    }

    private var results: some View {
        let historyAnswer = model.results.contains { if case .historyAnswer = $0.content { return true }; return false }
        let height = CGFloat(max(1, model.results.count)) * LauncherLayout.rowHeight
            + (historyAnswer ? LauncherLayout.rowHeight : 0)
            + CGFloat(model.headings.count) * LauncherLayout.headingHeight
            + (showsPausedBanner ? LauncherLayout.bannerHeight : 0)
            + (model.showsNoClipMatches ? LauncherLayout.headingHeight + LauncherLayout.noClipsHeight : 0)
            + 2 * Space.lg
        let hasPreview = model.isPeeking || model.selectedItem?.expandedText != nil
        let available = max(LauncherLayout.rowHeight,
                            model.maxContentHeight - (hasPreview ? LauncherLayout.previewHeight : 0))
        return VStack(spacing: 0) {
            if model.results.isEmpty {
                VStack(spacing: Space.md) {
                    if showsPausedBanner { pausedBanner }
                    Text(emptyMessage)
                        .font(.yankBody(TypeScale.body))
                        .foregroundStyle(Color.yankTextTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                    .frame(height: max(min(height, available), LauncherLayout.emptyHeight))
                    .onAppear { onResultsAtTop(true) }
                    .onGeometryChange(for: CGRect.self, of: {
                        $0.frame(in: .named(LauncherLayout.coordinateSpace))
                    }, action: onResultsViewport)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if showsPausedBanner { pausedBanner }
                            if model.showsNoClipMatches { noClipMatches }
                            ForEach(Array(model.results.enumerated()), id: \.element.id) { index, item in
                                if let heading = model.headings[item.id] { groupHeading(heading) }
                                row(item, index: index)
                                    .id(item.id)
                                    .transition(reduceMotion ? .identity : .opacity)
                            }
                        }
                        .padding(.horizontal, Space.lg)
                        .padding(.vertical, Space.lg)
                        .animation(reduceMotion || model.suppressesResultMotion ? nil : .spring(
                            response: MotionDuration.quick, dampingFraction: 0.86
                        ), value: model.selectedItem?.id)
                        .animation(reduceMotion || model.suppressesResultMotion ? nil : .spring(
                            response: MotionDuration.state, dampingFraction: 0.86
                        ), value: model.results.map(\.id))
                        .onGeometryChange(for: Bool.self, of: {
                            $0.frame(in: .named(LauncherLayout.resultsCoordinateSpace)).minY >= -Hairline.width
                        }, action: onResultsAtTop)
                    }
                    .coordinateSpace(name: LauncherLayout.resultsCoordinateSpace)
                    .scrollIndicators(.never)
                    .onChange(of: model.selectedItem?.id, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .id(model.openRequest)
                .frame(height: min(height, available))
                .onGeometryChange(for: CGRect.self, of: {
                    $0.frame(in: .named(LauncherLayout.coordinateSpace))
                }, action: onResultsViewport)
                if let item = model.selectedItem, let expanded = item.expandedText {
                    if item.isRewrittenPreview {
                        ZStack {
                            previewText(expanded)
                                .id("\(item.id.storageKey)-\(expanded)")
                                .transition(.opacity)
                        }
                        .animation(reduceMotion ? nil : .easeInOut(duration: MotionDuration.state), value: expanded)
                    } else {
                        previewText(expanded)
                    }
                } else if model.isPeeking, let item = model.selectedItem,
                          !AppLockController.shared.isLocked || !isLockedPreviewItem(item) {
                    LauncherResultPreview(item: item, store: store, onPaste: { onRun(item, .paste) }) {
                        await model.peekText(for: item)
                    }
                        .id(item.id)
                }
            }
        }
    }

    private var showsPausedBanner: Bool { model.showsStart && model.capturePaused }

    private var emptyMessage: String {
        model.query.isEmpty ? "Copy something. It shows up here." : "No clips match “\(model.query)”."
    }

    private func groupHeading(_ title: String) -> some View {
        Text(title)
            .yankSectionLabel()
            .padding(.horizontal, LauncherLayout.rowGap)
            .padding(.bottom, Space.xs)
            .frame(maxWidth: .infinity, alignment: .bottomLeading)
            .frame(height: LauncherLayout.headingHeight)
            .accessibilityAddTraits(.isHeader)
    }

    private var noClipMatches: some View {
        VStack(spacing: 0) {
            groupHeading("Recent")
            Text("No clips match “\(model.query)”.")
                .font(.yankBody(TypeScale.body))
                .foregroundStyle(Color.yankTextTertiary)
                .padding(.horizontal, LauncherLayout.rowGap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: LauncherLayout.noClipsHeight)
        }
    }

    private var pausedBanner: some View {
        HStack(spacing: LauncherLayout.rowGap) {
            Image(systemName: "pause")
                .frame(width: LauncherLayout.iconSize)
                .accessibilityHidden(true)
            Text("Paused. New copies are not kept.")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Resume") { model.resumeCapture() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .font(.system(size: TypeScale.body))
        .padding(.horizontal, LauncherLayout.rowGap)
        .frame(height: LauncherLayout.bannerHeight - Space.md)
        .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: Radius.inset))
        .padding(.bottom, Space.md)
    }

    private func isLockedPreviewItem(_ item: LauncherItem) -> Bool {
        switch item.content {
        case .clip, .saved, .historyAnswer, .memorySource, .lockedContent: return true
        default: return false
        }
    }

    private func historyCloud(for item: LauncherItem) -> Binding<Bool>? {
        guard case .historyAnswer = item.content, model.historyCanChooseCloud else { return nil }
        return Binding(get: { model.historyUsesCloud }, set: { model.setHistoryCloud($0) })
    }

    private func historyHiddenNote(for item: LauncherItem) -> String? {
        guard case .historyAnswer = item.content, model.historyHiddenCount > 0 else { return nil }
        return "\(model.historyHiddenCount) kept on this Mac"
    }

    private func row(_ item: LauncherItem, index: Int) -> some View {
        let selected = model.selectedItem?.id == item.id
        let staggered = index < LauncherLayout.staggeredRowCount
        let revealed = !staggered || revealedRequest == model.openRequest
        let fixing = model.fixingSelectionID == item.id ? "Fixing…" : nil
        let failure = model.failedAction?.id == item.id ? model.failedAction?.message : nil
        let row = LauncherRow(
            item: item, store: store, status: fixing ?? (selected ? model.pendingConfirmation?.prompt : nil) ?? failure,
            number: index < LauncherLayout.numberedLimit ? index + 1 : nil,
            shortcut: item.shortcutLabel,
            selected: selected,
            hint: selected ? rowHint(for: item) : nil,
            selectionHighlight: reduceMotion || model.suppressesResultMotion ? nil : selectionHighlight,
            showsKind: showsKind(for: item, index: index),
            historyCloud: historyCloud(for: item),
            historyHiddenNote: historyHiddenNote(for: item),
            isWorking: model.isAskingScreen(item),
            markedOrder: model.markOrder(of: item),
            onRun: { onRun(item, item.command.defaultAction) }
        )
        .onGeometryChange(for: CGRect?.self) { geometry in
            selected ? geometry.frame(in: .named(LauncherLayout.coordinateSpace)) : nil
        } action: { rect in
            if let rect { onAnchor(rect) }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(LauncherLayout.coordinateSpace)) }) {
            onRowFrame(item.id, $0)
        }
        .onDisappear { onRowFrame(item.id, nil) }
        .modifier(LauncherPressMotion(
            request: model.rowPress, row: item.id, reduceMotion: reduceMotion
        ))
        .opacity(revealed ? 1 : 0)
        .offset(y: revealed || reduceMotion ? 0 : Space.xs)
        .animation(reduceMotion ? .easeOut(duration: MotionDuration.instant) : .easeOut(
            duration: LauncherLayout.transitionDuration
        ).delay(Double(index) * LauncherLayout.rowStagger), value: revealed)
        .modifier(HistorySourceFade(order: model.historySourceOrder(item.id), reveal: model.historyReveal))
        return fileDrag(row, for: item)
    }

    @ViewBuilder
    private func fileDrag<Row: View>(_ row: Row, for item: LauncherItem) -> some View {
        if item.canDragFile, !AppLockController.shared.isLocked {
            row.onDrag { model.dragFileClip(item) }
        } else {
            row
        }
    }

    private func rowHint(for item: LauncherItem) -> String? {
        if model.pendingConfirmation != nil { return "Confirm" }
        return item.takesQuery ? "Query" : model.selectedAction?.title
    }

    private func showsKind(for item: LauncherItem, index: Int) -> Bool {
        switch item.content {
        case .historyQuestion, .historyAnswer, .memorySource, .forgetMemoryAppOption: return false
        default: break
        }
        return !model.isInSelectionMode && !model.pickingForgetMemoryApp
            && !model.results[...index].contains { model.headings[$0.id] != nil }
    }

private struct HistorySourceFade: ViewModifier {
    let order: Int?
    let reveal: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    private static let fade: Double = 0.28
    private static let stagger: Double = 0.06

    func body(content: Content) -> some View {
        content
            .opacity(order == nil || visible ? 1 : 0)
            .onChange(of: reveal, initial: true) { _, _ in
                guard let order else {
                    visible = true
                    return
                }
                if reduceMotion {
                    visible = true
                    return
                }
                visible = false
                withAnimation(.easeOut(duration: Self.fade).delay(Double(order) * Self.stagger)) {
                    visible = true
                }
            }
    }
}

    private var showsFooter: Bool {
        model.agentAnswer == nil
            && (model.footerMeter != nil || model.toneCard != nil || model.draft != nil || !model.markedClipIDs.isEmpty)
    }

    private var footer: some View {
        HStack(spacing: Space.xl) {
            if let meter = model.footerMeter {
                LauncherTokenMeter(input: meter)
            }
            Spacer(minLength: 0)
            if let tone = model.toneCard {
                Button { _ = model.dismissToneCard() } label: { hint("Back", keys: ["Esc"]) }
                    .buttonStyle(.plain)
                Button(action: onReplaceTone) { hint("Replace", keys: ["↵"]) }
                    .buttonStyle(.plain)
                    .disabled(tone.readyText == nil)
                Button(action: onCopyTone) { hint("Copy", keys: ["⌘", "↵"]) }
                    .buttonStyle(.plain)
                    .disabled(tone.readyText == nil)
            } else if model.draft != nil {
                Button("Cancel") { _ = model.cancelDraft() }
                Button("Save", action: onRunSelected)
                    .buttonStyle(YankButtonStyle(role: .primary))
                    .disabled(!model.canSaveDraft)
            } else if !model.markedClipIDs.isEmpty {
                Text("\(model.markedClipIDs.count) selected")
                Button { _ = model.clearMarks() } label: { hint("Clear", keys: ["Esc"]) }
                    .buttonStyle(.plain)
                Button(action: onRunSelected) { hint("Paste in order", keys: ["↵"]) }
                    .buttonStyle(.plain)
            }
        }
        .font(.system(size: TypeScale.control))
        .foregroundStyle(Color.yankTextTertiary)
        .padding(.horizontal, Space.xl)
        .frame(height: LauncherLayout.footerHeight)
    }

    private func hint(_ title: String, keys: [String]) -> some View {
        HStack(spacing: Space.sm) {
            Text(title).lineLimit(1)
            LauncherKeycaps(keys: keys)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct LauncherPressMotion: ViewModifier {
    let request: LauncherRowPress?
    let row: LauncherCommand.ID
    let reduceMotion: Bool
    @State private var trigger = 0

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: CGFloat(1), trigger: trigger) { view, scale in
                view.scaleEffect(scale)
            } keyframes: { _ in
                KeyframeTrack(\.self) {
                    MoveKeyframe(LauncherLayout.pressScale)
                    CubicKeyframe(1, duration: LauncherLayout.pressDuration)
                }
            }
            .onChange(of: request) { _, request in
                if !reduceMotion, request?.id == row { trigger &+= 1 }
            }
    }
}

struct LauncherRule: View {
    var body: some View {
        Rectangle().fill(Color.yankHairline).frame(height: Hairline.width)
            .accessibilityHidden(true)
    }
}

private func previewText(_ text: String) -> some View {
    ScrollView {
        Text(text)
            .font(.yankBody(TypeScale.body))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
    }
    .frame(height: LauncherLayout.previewHeight)
}

private struct LauncherResultPreview: View {
    let item: LauncherItem
    let store: ClipboardStore
    let onPaste: () -> Void
    let load: () async -> String?
    @State private var content: String?
    @State private var thumbnail: NSImage?
    @State private var draft: String?
    @State private var saveFailed = false

    private var editableClip: ClipboardItem? {
        guard case let .clip(clip) = item.content, clip.type == .text, content != nil else { return nil }
        return clip
    }

    var body: some View {
        VStack(spacing: 0) {
            LauncherRule()
            if draft != nil {
                TextEditor(text: Binding(get: { draft ?? "" }, set: { draft = $0 }))
                    .font(.yankBody(TypeScale.body))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, Space.lg)
                    .padding(.vertical, Space.sm)
                    .frame(height: LauncherLayout.previewHeight)
                    .accessibilityLabel("Clip text")
            } else if case let .clip(clip) = item.content, clip.type == .image {
                ClipThumbnail(item: clip, store: store, contentMode: .fit)
                    .frame(height: LauncherLayout.previewHeight)
            } else if let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFit()
                    .frame(height: LauncherLayout.previewHeight)
            } else if let content {
                previewText(content)
            }
            if case .clip = item.content {
                LauncherRule()
                HStack(spacing: Space.md) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(item.command.title).lineLimit(1)
                        if saveFailed {
                            Text("Could not save the change.")
                                .font(.yankBody(TypeScale.caption))
                                .foregroundStyle(Color.yankDanger)
                        } else if let detail = item.command.subtitle {
                            Text(detail)
                                .font(.yankBody(TypeScale.caption))
                                .foregroundStyle(Color.yankTextTertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    actions
                }
                .font(.system(size: TypeScale.body))
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.md)
            }
        }
        .task {
            if case let .file(url) = item.icon {
                content = url.path
                let side = LauncherLayout.previewHeight
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                                           scale: 2, representationTypes: .thumbnail)
                do {
                    thumbnail = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
                } catch {
                    if !Task.isCancelled { Log.app.debug("Could not preview the launcher file.") }
                }
            } else if case let .application(url?) = item.icon {
                content = url.path
            } else {
                content = await load()
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        if let text = draft, let clip = editableClip {
            Button("Cancel") {
                draft = nil
                saveFailed = false
            }
            Button("Save") { save(text, in: clip) }
                .buttonStyle(YankButtonStyle(role: .primary))
                .disabled(text.allSatisfy(\.isWhitespace))
        } else {
            if editableClip != nil {
                Button("Edit…") { draft = content }
            }
            Button("Paste", action: onPaste)
                .buttonStyle(YankButtonStyle(role: .primary))
        }
    }

    private func save(_ text: String, in clip: ClipboardItem) {
        Task {
            if await store.editText(text, in: clip) {
                content = text
                draft = nil
                saveFailed = false
            } else {
                saveFailed = true
            }
        }
    }
}
