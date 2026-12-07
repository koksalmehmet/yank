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
    let onTranslated: @MainActor @Sendable () -> Void
    let onReplaceTone: () -> Void
    let onCopyTone: () -> Void
    let onRunDoPlan: () -> Void
    let onCloseDoPlan: () -> Void
    let onMakeTool: () -> Void
    let onResumeDoPlan: () -> Void
    let onSkipDoPlan: () -> Void
    let onCopyContext: () -> Void
    let onPasteContext: () -> Void
    let onAskScreen: () -> Void
    let onSendPrompt: () -> Void
    let onDoPlanFrame: (CGRect) -> Void
    let searchEditor: () -> NSTextView?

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
                .modifier(YankPanelMaterial(radius: Radius.window))
                .frame(maxHeight: .infinity, alignment: .top)
                .tint(AppTheme.active.foreground)
                .defaultFocus($focusedSearchRequest, model.isOpen ? model.openRequest : nil)
        )))
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let plan = model.doPlan {
                planCard(plan)
            } else if let tone = model.toneCard {
                toneCard(tone)
            } else if let pack = model.contextPack {
                contextPackCard(pack)
            } else if let screen = model.screenAsk {
                screenAskCard(screen)
            } else if let composer = model.promptComposer {
                promptCard(composer)
            } else if let open = model.draft {
                draftEditor(open)
            } else if let item = model.recordingKeyFor {
                keyRecorder(for: item)
            } else {
                searchField
                VStack(spacing: 0) {
                    LauncherRule()
                    results
                        .appLockReveal(sequence: AppLockController.shared.unlockSequence)
                }
                .task(id: model.openRequest) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    revealedRequest = model.openRequest
                }
            }
            if model.doPlan == nil, model.contextPack == nil, model.screenAsk == nil,
               model.promptComposer == nil, showsFooter {
                VStack(spacing: 0) {
                    LauncherRule()
                    footer
                }
                .transition(.opacity)
            }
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
    private func contextPackCard(_ pack: ContextPackDocument) -> some View {
        LauncherContextPackCard(
            document: pack, clips: model.contextClipChoices(), maxHeight: model.maxContentHeight,
            modelName: model.tokenModelName,
            onHideSecrets: { model.setContextHideSecrets($0) },
            onRemove: { model.removeContextPart($0) },
            onAddClip: { model.addContextClip($0) },
            onAddFiles: { model.addContextFiles() },
            onCopy: onCopyContext, onPaste: onPasteContext
        )
    }

    @ViewBuilder
    private func screenAskCard(_ screen: ScreenAskSession) -> some View {
        LauncherScreenAskCard(
            session: screen, maxHeight: model.maxContentHeight, modelName: model.tokenModelName,
            onSelectWindow: { model.selectScreenWindow($0) },
            onQuestion: { model.setScreenQuestion($0) }, onAsk: onAskScreen
        )
    }

    @ViewBuilder
    private func promptCard(_ composer: PromptComposer) -> some View {
        LauncherPromptCard(
            composer: composer, modelName: model.tokenModelName,
            onTitle: { model.setPromptTitle($0) }, onBody: { model.setPromptBody($0) },
            onField: { model.setPromptField($0, value: $1) },
            onSave: { model.saveNewPrompt() }, onSend: onSendPrompt
        )
    }

    @ViewBuilder
    private func draftEditor(_ open: LauncherLibraryDraft) -> some View {
        if open.kind == .snippet, AppLockController.shared.isLocked {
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
            LauncherEditor(draft: draft, validationError: model.editorError, aliasError: model.aliasError,
                           canWrite: model.canWriteDraft, saveFailed: model.draftSaveFailed,
                           availableLibraries: model.availableSharedLibraries)
                .frame(height: min(model.maxContentHeight, LauncherLayout.editorHeight))
                .appLockReveal(sequence: AppLockController.shared.unlockSequence)
        }
    }

    private func observingFocus(_ view: some View) -> some View {
        view
        .onChange(of: model.openRequest, initial: true) { _, request in
            guard model.isOpen, model.draft == nil, model.toneCard == nil, !model.agentCard else { return }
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
        .onChange(of: model.agentCard) { _, card in
            if card { focusedSearchRequest = nil } else { focusSearch() }
        }
        .onChange(of: model.draft != nil) { _, hasDraft in
            if !hasDraft { focusSearch() }
        }
        .onChange(of: model.recordingKeyFor?.id) { _, id in
            if id == nil { focusSearch() }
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
        .onChange(of: model.scope) { focusSearch() }
        .onChange(of: model.queryLink?.id) { focusSearch() }
        .onChange(of: model.pasteStackCount) { model.refreshPasteStack() }
        .onChange(of: model.clipChangeToken) { model.refreshClips() }
        .onChange(of: model.clipSources) { model.refreshClips() }
        .onChange(of: model.pendingClipDeletion) { model.refreshClips() }
        .onChange(of: model.snippetClipboardText) { model.refreshSnippetClipboard() }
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
                  model.draft == nil, model.doPlan == nil, model.toneCard == nil, !model.agentCard,
                  model.recordingKeyFor == nil,
                  model.selection.actionIndex == nil else { return }
            focusedSearchRequest = request
        }
    }

    private var searchField: some View {
        let prefix = model.prefixPill?.kind
        let sourceSelection = model.sourceSelectionPreview
        let placeholder = if sourceSelection != nil {
            "Filter actions"
        } else if model.pickingForgetMemoryApp {
            "Filter apps"
        } else if model.queryLink != nil {
            "Query"
        } else {
            switch model.scope {
            case .all: "Search"
            case .clips: "Search clips"
            case .snippets: "Search snippets"
            case .quicklinks: "Search quicklinks"
            }
        }
        let searchText = Binding(
            get: { model.searchFieldText },
            set: { model.editSearchField($0, editor: searchEditor) }
        )
        return HStack(spacing: Space.lg) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: LauncherLayout.fieldType))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let link = model.queryLink {
                searchPill(link.name)
            }
            if let prefix {
                searchPill(prefix.label)
                    .accessibilityLabel("\(prefix.label) mode")
                    .accessibilityAddTraits(.isSelected)
                    .transition(reduceMotion ? .identity : .offset(x: -Space.md).combined(with: .opacity))
            }
            if let sourceSelection {
                searchPill("Selection", preview: sourceSelection)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Selection")
                    .accessibilityValue(sourceSelection)
                    .transition(reduceMotion ? .identity : .scale(scale: LauncherLayout.selectionPillOpeningScale, anchor: .leading)
                        .combined(with: .offset(x: -Space.md)).combined(with: .opacity))
            }
            TextField(placeholder, text: model.queryLink == nil ? searchText : $model.linkQuery,
                      prompt: Text(placeholder).foregroundStyle(Color.yankTextTertiarySelected))
                .textFieldStyle(.plain)
                .font(.system(size: LauncherLayout.fieldType))
                .focused($focusedSearchRequest, equals: model.openRequest)
                .accessibilityAddTraits(.isSearchField)
            if sourceSelection == nil, model.queryLink == nil, !model.pickingForgetMemoryApp,
               model.availableScopes.count > 1 {
                Picker("Search scope", selection: Binding(get: { model.scope }, set: { model.selectScope($0) })) {
                    ForEach(model.availableScopes, id: \.self) { scope in
                        Text(scope.rawValue.capitalized).tag(scope)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            }
        }
        .padding(.horizontal, Space.xl)
        .frame(height: LauncherLayout.searchHeight)
        .animation(reduceMotion ? nil : .spring(duration: LauncherLayout.transitionDuration), value: prefix)
        .animation(reduceMotion ? nil : .spring(duration: LauncherLayout.transitionDuration), value: sourceSelection)
    }

    private func searchPill(_ label: String, preview: String? = nil) -> some View {
        HStack(spacing: Space.sm) {
            Text(label).layoutPriority(1)
            if let preview {
                Text(preview).foregroundStyle(.secondary)
            }
        }
            .font(.system(size: TypeScale.input, weight: .semibold))
            .lineLimit(1)
            .frame(maxWidth: LauncherLayout.queryTokenMaxWidth)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, Space.md)
            .padding(.vertical, Space.xs)
            .background(Color.yankSubtleFill, in: Capsule())
    }

    private var results: some View {
        let historyAnswer = model.results.contains { if case .historyAnswer = $0.content { return true }; return false }
        let height = CGFloat(max(1, model.results.count)) * LauncherLayout.rowHeight
            + (historyAnswer ? LauncherLayout.rowHeight : 0)
            + CGFloat(model.headings.count) * LauncherLayout.headingHeight
            + (showsPausedBanner ? LauncherLayout.bannerHeight : 0)
            + (model.showsNoClipMatches ? LauncherLayout.headingHeight + LauncherLayout.noClipsHeight : 0)
            + 2 * Space.sm
        let hasLearningPreview = model.translationLearning != nil && model.selectedItem?.isTranslationReady == true
        let hasPreview = model.isPeeking || hasLearningPreview || model.selectedItem?.expandedText != nil
        let available = max(LauncherLayout.rowHeight,
                            model.maxContentHeight - (hasPreview ? LauncherLayout.previewHeight : 0))
        return VStack(spacing: 0) {
            if model.results.isEmpty {
                VStack(spacing: Space.md) {
                    if showsPausedBanner { pausedBanner }
                    Text(emptyMessage)
                        .font(.system(size: TypeScale.body))
                        .foregroundStyle(Color.yankTextTertiarySelected)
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
                        .padding(.horizontal, Space.md)
                        .padding(.vertical, Space.sm)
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
                if let learning = model.translationLearning, model.selectedItem?.isTranslationReady == true {
                    LauncherLearningTranslationView(state: learning)
                        .id(learning.id)
                } else if let item = model.selectedItem, let expanded = item.expandedText {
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
        if model.isLoadingEmoji { return "Loading…" }
        return model.query.isEmpty ? "Copy something. It shows up here." : "No matches for “\(model.query)”"
    }

    private func groupHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: TypeScale.caption, weight: .semibold))
            .foregroundStyle(Color.yankTextTertiarySelected)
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
                .font(.system(size: TypeScale.body))
                .foregroundStyle(Color.yankTextTertiarySelected)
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
        .background(Color.yankSubtleFill, in: RoundedRectangle(cornerRadius: LauncherLayout.rowRadius))
        .padding(.bottom, Space.md)
    }

    private func isLockedPreviewItem(_ item: LauncherItem) -> Bool {
        switch item.content {
        case .clip, .snippet, .historyAnswer, .memorySource, .lockedContent: return true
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
        return LauncherRow(
            item: item, store: store, status: fixing ?? (selected ? model.pendingConfirmation?.prompt : nil) ?? failure,
            number: index < LauncherLayout.numberedLimit ? index + 1 : nil,
            alias: model.alias(for: item),
            shortcut: model.settingShortcut(for: item)?.displayString ?? item.shortcutLabel,
            selected: selected,
            hint: selected ? rowHint(for: item) : nil,
            selectionHighlight: reduceMotion || model.suppressesResultMotion ? nil : selectionHighlight,
            showsKind: showsKind(for: item, index: index),
            historyCloud: historyCloud(for: item),
            historyHiddenNote: historyHiddenNote(for: item),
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
        model.footerMeter != nil || model.recordingKeyFor != nil || model.toneCard != nil || model.draft != nil
    }

    private var footer: some View {
        HStack(spacing: Space.xl) {
            if let meter = model.footerMeter {
                LauncherTokenMeter(input: meter)
            }
            Spacer(minLength: 0)
            if model.recordingKeyFor != nil {
                Button { model.cancelRecordingKey() } label: { hint("Cancel", keys: ["Esc"]) }
                    .buttonStyle(.plain)
            } else if let tone = model.toneCard {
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
                    .buttonStyle(.borderedProminent)
                    .tint(Color.yankAmber)
                    .foregroundStyle(Color.yankAmberInk)
                    .disabled(!model.canSaveDraft)
            }
        }
        .font(.system(size: TypeScale.control))
        .foregroundStyle(Color.yankTextTertiarySelected)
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

    private func keyRecorder(for item: LauncherItem) -> some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text(item.command.title)
                .font(.system(size: TypeScale.input, weight: .semibold))
            Text(model.shortcutError ?? "Press a shortcut")
                .foregroundStyle(model.shortcutError == nil ? Color.yankTextTertiarySelected : Color.yankDanger)
            if model.settingShortcut(for: item) != nil {
                Button("Remove shortcut") { model.removeRecordedKey() }
            }
        }
        .font(.system(size: TypeScale.body))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Space.xl)
        .background {
            KeyRecorder(isRecording: true, onRecord: { code, modifiers in
                model.recordKey(.init(keyCode: code, modifiers: modifiers))
            }, onConflict: { conflict in
                if let conflict { model.shortcutError = "\(conflict) is reserved by macOS." }
            }, onCancel: { model.cancelRecordingKey() })
        }
    }
}

enum LauncherSearchPrefix: Character {
    case snippets = ";"
    case calculate = "="
    case commands = ">"
    case emoji = ":"
    case ask = "?"

    static func match(in query: String) -> (kind: Self, end: String.Index)? {
        let leading = query.drop(while: \.isWhitespace)
        guard let marker = leading.first, let kind = Self(rawValue: marker) else { return nil }
        return (kind, leading.index(after: leading.startIndex))
    }

    var label: String {
        switch self {
        case .snippets: "Snippets"
        case .calculate: "Calculate"
        case .commands: "Commands"
        case .emoji: "Emoji"
        case .ask: "Ask"
        }
    }
}

extension LauncherModel {
    fileprivate var prefixPill: (kind: LauncherSearchPrefix, end: String.Index)? {
        guard scope == .all, queryLink == nil, !isInSelectionMode,
              let prefix = LauncherSearchPrefix.match(in: query) else { return nil }
        if prefix.kind == .emoji && !isEmojiSearch { return nil }
        return prefix
    }

    fileprivate var searchFieldText: String {
        guard let prefixPill else { return query }
        return String(query[prefixPill.end...])
    }

    fileprivate func editSearchField(_ text: String, editor searchEditor: () -> NSTextView?) {
        if let prefixPill {
            query = String(query[..<prefixPill.end]) + text
            return
        }
        query = text
        guard let prefixPill, let editor = searchEditor(), editor.isFieldEditor, !editor.hasMarkedText(),
              editor.string == text else { return }
        let prefixRange = NSRange(text.startIndex..<prefixPill.end, in: text)
        let selection = editor.selectedRange()
        editor.insertText("", replacementRange: prefixRange)
        guard selection.location != NSNotFound else { return }
        let start = max(0, selection.location - prefixRange.length)
        let end = max(start, NSMaxRange(selection) - prefixRange.length)
        editor.setSelectedRange(NSRange(location: start, length: end - start))
    }

    func removePrefixPillIfEmpty() -> Bool {
        guard let prefixPill, prefixPill.end == query.endIndex else { return false }
        query = ""
        return true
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
            .font(.system(size: TypeScale.body))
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
                    .font(.system(size: TypeScale.body))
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
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(Color.yankDanger)
                        } else if let detail = item.command.subtitle {
                            Text(detail)
                                .font(.system(size: TypeScale.caption))
                                .foregroundStyle(Color.yankTextTertiarySelected)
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
                .buttonStyle(.borderedProminent)
                .tint(Color.yankAmber)
                .foregroundStyle(Color.yankAmberInk)
                .disabled(text.allSatisfy(\.isWhitespace))
        } else {
            if editableClip != nil {
                Button("Edit…") { draft = content }
            }
            Button("Paste", action: onPaste)
                .buttonStyle(.borderedProminent)
                .tint(Color.yankAmber)
                .foregroundStyle(Color.yankAmberInk)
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
