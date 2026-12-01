// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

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
    @State private var typedRequest: Int?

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
                .animation(foldAnimation, value: model.foldState.isUnfolded)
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
                if model.foldState.isUnfolded {
                    VStack(spacing: 0) {
                        LauncherRule()
                        results
                            .appLockReveal(sequence: AppLockController.shared.unlockSequence)
                    }
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .identity,
                        removal: .offset(y: -Space.xs).combined(with: .opacity)
                    ))
                    .task(id: model.openRequest) {
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        revealedRequest = model.openRequest
                    }
                }
            }
            if model.doPlan == nil, model.contextPack == nil, model.screenAsk == nil,
               model.promptComposer == nil, model.showsExpandedPanel {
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
                         onMakeTool: onMakeTool,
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
        .onChange(of: model.foldState.isUnfolded) { _, unfolded in
            if !unfolded { revealedRequest = nil }
        }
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
        .onChange(of: model.query, initial: true) { _, query in
            if !query.isEmpty { typedRequest = model.openRequest }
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

    private var foldAnimation: Animation {
        if reduceMotion { return .easeOut(duration: MotionDuration.instant) }
        return model.foldState.isUnfolded
            ? .spring(response: LauncherLayout.unfoldingDuration, dampingFraction: 0.86)
            : .easeOut(duration: LauncherLayout.foldingDuration)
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
        let showsTips = model.isOpen && !model.foldState.isUnfolded && model.scope == .all
            && sourceSelection == nil && model.queryLink == nil && model.query.isEmpty && typedRequest != model.openRequest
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
            YankBrandGlyph(size: IconSize.launcherGlyph)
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
                      prompt: Text(showsTips ? "" : placeholder).foregroundStyle(Color.yankTextTertiarySelected))
                .textFieldStyle(.plain)
                .font(.system(size: LauncherLayout.fieldType))
                .focused($focusedSearchRequest, equals: model.openRequest)
                .accessibilityAddTraits(.isSearchField)
                .overlay(alignment: .leading) {
                    if showsTips {
                        LauncherSearchTips(aiEnabled: model.aiEnabled)
                            .id(model.openRequest)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .transition(.identity)
                    }
                }
        }
        .padding(.horizontal, Space.xl)
        .frame(height: LauncherLayout.searchHeight)
        .animation(reduceMotion ? nil : .spring(duration: LauncherLayout.foldingDuration), value: prefix)
        .animation(reduceMotion ? nil : .spring(duration: LauncherLayout.foldingDuration), value: sourceSelection)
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
        let dividers = model.results.contains { if case .webSearch = $0.content { return true }; return false }
        let historyAnswer = model.results.contains { if case .historyAnswer = $0.content { return true }; return false }
        let height = CGFloat(max(1, model.results.count)) * LauncherLayout.rowHeight
            + (historyAnswer ? LauncherLayout.rowHeight : 0)
            + CGFloat(model.headings.count) * LauncherLayout.headingHeight
            + 2 * Space.sm + (dividers ? 2 * Space.xs + Hairline.width : 0)
        let hasLearningPreview = model.translationLearning != nil && model.selectedItem?.isTranslationReady == true
        let hasPreview = model.isPeeking || hasLearningPreview || model.selectedItem?.expandedText != nil
        let available = max(LauncherLayout.rowHeight,
                            model.maxContentHeight - (hasPreview ? LauncherLayout.previewHeight : 0))
        return VStack(spacing: 0) {
            if model.results.isEmpty {
                Text(model.isLoadingEmoji ? "Loading…" : "No matches")
                    .font(.system(size: TypeScale.body))
                    .foregroundStyle(Color.yankTextTertiarySelected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(height: min(height, available))
                    .onAppear { onResultsAtTop(true) }
                    .onGeometryChange(for: CGRect.self, of: {
                        $0.frame(in: .named(LauncherLayout.coordinateSpace))
                    }, action: onResultsViewport)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.results.enumerated()), id: \.element.id) { index, item in
                                if let heading = model.headings[item.id] {
                                    Text(heading)
                                        .font(.system(size: TypeScale.caption, weight: .semibold))
                                        .foregroundStyle(Color.yankTextTertiarySelected)
                                        .padding(.horizontal, Space.md)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .frame(height: LauncherLayout.headingHeight)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                if isFirstWebRow(item, at: index) {
                                    LauncherRule().padding(.horizontal, Space.md).padding(.vertical, Space.xs)
                                }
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
                    LauncherResultPreview(item: item, store: store) { await model.peekText(for: item) }
                        .id(item.id)
                }
            }
        }
    }

    private func isFirstWebRow(_ item: LauncherItem, at index: Int) -> Bool {
        guard case .webSearch = item.content else { return false }
        if index > 0, case .webSearch = model.results[index - 1].content { return false }
        return true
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
        return "\(model.historyHiddenCount) hidden"
    }

    private func row(_ item: LauncherItem, index: Int) -> some View {
        let selected = model.selectedItem?.id == item.id
        let staggered = index < LauncherLayout.staggeredRowCount
        let revealed = !staggered || revealedRequest == model.openRequest
        let fixing = model.fixingSelectionID == item.id ? "Fixing…" : nil
        let failure = model.failedAction?.id == item.id ? model.failedAction?.message : nil
        return LauncherRow(
            item: item, store: store, status: fixing ?? (selected ? model.pendingConfirmation?.prompt : nil) ?? failure,
            number: model.showsStart && model.startPinnedRange.contains(index)
                ? index - model.startPinnedRange.lowerBound + 1 : nil,
            alias: model.alias(for: item),
            shortcut: model.settingShortcut(for: item)?.displayString ?? item.shortcutLabel,
            selected: selected,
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
            duration: LauncherLayout.foldingDuration
        ).delay(Double(index) * LauncherLayout.rowStagger), value: revealed)
        .modifier(HistorySourceFade(order: model.historySourceOrder(item.id), reveal: model.historyReveal))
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
                Button(action: onRunSelected) { hint("Save", keys: ["⌘", "↵"]) }
                    .buttonStyle(.plain)
                    .disabled(!model.canSaveDraft)
            } else if let item = model.selectedItem, case .doRequest = item.content {
                Button(action: onRunSelected) { hint(item.command.defaultAction.title, keys: ["↵"]) }
                    .buttonStyle(.plain)
            } else {
                if model.canUndoDeletion { hint("Undo", keys: ["⌘", "Z"]) }
                if model.selectedItem?.isTranslationReady == true,
                   model.translationLearning?.document.annotatedWords.isEmpty == false {
                    hint("Words", keys: ["←", "→"])
                }
                if model.selectedItem?.takesQuery == true { hint("Query", keys: ["⇥"]) }
                Button(action: onRunSelected) {
                    hint(model.pendingConfirmation != nil ? "Confirm" : (model.selectedAction?.title ?? "Open"), keys: ["↵"])
                }
                .buttonStyle(.plain)
                .disabled(model.selectedAction == nil)
                if let item = model.selectedItem, item.canCopyWithReturn(inSelectionMode: model.isInSelectionMode) {
                    Button { onRun(item, .copy) } label: { hint("Copy", keys: ["⌘", "↵"]) }
                        .buttonStyle(.plain)
                }
                if model.selectedItem.map({ item in
                    if case let .setting(setting) = item.content { return setting != .darkAppearance }
                    return true
                }) ?? true {
                    Button { model.openActions() } label: { hint("Actions", keys: ["⌘", "K"]) }
                        .buttonStyle(.plain)
                        .disabled(model.selectedActions.isEmpty)
                }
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

private struct LauncherSearchTips: View {
    let aiEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0

    private static let interval: Duration = .seconds(4)
    private static let searchTips = ["Search", "Ask: what did I copy about…?", "Do: move my screenshots to…", "; for snippets", "= to calculate", "> for commands"]

    var body: some View {
        let tips = Self.searchTips + (aiEnabled ? ["? to ask"] : [])
        let tip = tips[index % tips.count]
        ZStack(alignment: .leading) {
            Text(tip)
                .font(.system(size: LauncherLayout.fieldType))
                .foregroundStyle(Color.yankTextTertiarySelected)
                .lineLimit(1)
                .id(tip)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .offset(y: Space.xs).combined(with: .opacity),
                    removal: .offset(y: -Space.xs).combined(with: .opacity)
                ))
        }
        .animation(YankMotion.quick(reduceMotion), value: tip)
        .task(id: aiEnabled) {
            index = 0
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: Self.interval)
                    if !Task.isCancelled { index = (index + 1) % tips.count }
                }
            } catch is CancellationError {
                return
            } catch {
                Log.app.warning("Could not wait for the next launcher search tip.")
            }
        }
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
    let load: () async -> String?
    @State private var content: String?
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            LauncherRule()
            if case let .clip(clip) = item.content, clip.type == .image {
                ClipThumbnail(item: clip, store: store, contentMode: .fit)
                    .frame(height: LauncherLayout.previewHeight)
            } else if let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFit()
                    .frame(height: LauncherLayout.previewHeight)
            } else if let content {
                previewText(content)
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
}
