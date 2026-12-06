// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import SwiftUI

struct ClipboardPanelAction: Identifiable {
    let title: String
    let symbol: String
    var keys: [String] = []
    var destructive = false
    var identity: String? = nil
    let run: @MainActor () -> Void

    var id: String { identity ?? title }

    func matches(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard keys.count == 2, keys.first == "⌘", modifiers == .command else { return false }
        if keys.last == "⌫" { return event.keyCode == kVK_Delete }
        return event.charactersIgnoringModifiers?.uppercased() == keys.last
    }
}

@MainActor
@Observable
final class ClipboardPanelActionsModel {
    let actions: [ClipboardPanelAction]
    var query = "" { didSet { index = 0 } }
    private(set) var index = 0

    init(actions: [ClipboardPanelAction]) { self.actions = actions }

    var filtered: [ClipboardPanelAction] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return actions.filter { action in words.allSatisfy { action.title.localizedCaseInsensitiveContains($0) } }
    }

    var selected: ClipboardPanelAction? {
        let rows = filtered
        return rows.indices.contains(index) ? rows[index] : nil
    }

    var height: CGFloat {
        LauncherLayout.actionFieldHeight + Hairline.width + 2 * Space.xs
            + CGFloat(min(LauncherLayout.actionVisibleLimit, max(1, actions.count))) * LauncherLayout.actionHeight
    }

    func move(_ delta: Int) {
        index = max(0, min(filtered.count - 1, index + delta))
    }
}

struct ClipboardPanelActionsPopover: View {
    @Bindable var model: ClipboardPanelActionsModel
    let onRun: (ClipboardPanelAction) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search actions", text: $model.query)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityAddTraits(.isSearchField)
                .padding(.horizontal, Space.lg)
                .frame(height: LauncherLayout.actionFieldHeight)
            LauncherRule()
            ScrollViewReader { (proxy: ScrollViewProxy) in
                ScrollView {
                    VStack(spacing: 0) {
                        if model.filtered.isEmpty {
                            Text("No matches").foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.md)
                                .frame(height: LauncherLayout.actionHeight)
                        }
                        ForEach(model.filtered) { action in
                            row(action).id(action.id)
                        }
                    }
                    .padding(Space.xs)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selected?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
        .font(.system(size: TypeScale.body))
        .frame(width: LauncherLayout.actionWidth, height: model.height)
        .modifier(YankPanelMaterial(radius: Radius.lg, material: .popover))
        .transaction { $0.disablesAnimations = true }
        .task {
            await Task.yield()
            focused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Actions")
    }

    private func row(_ action: ClipboardPanelAction) -> some View {
        let selected = action.id == model.selected?.id
        return Button(role: action.destructive ? .destructive : nil) {
            onRun(action)
        } label: {
            HStack(spacing: Space.md) {
                Image(systemName: action.symbol)
                    .frame(width: TypeScale.title)
                    .accessibilityHidden(true)
                Text(action.title).lineLimit(1)
                Spacer(minLength: 0)
                if !action.keys.isEmpty { LauncherKeycaps(keys: action.keys) }
            }
            .padding(.horizontal, Space.md)
            .frame(height: LauncherLayout.actionHeight)
            .foregroundStyle(action.destructive ? Color.yankDanger : Color.primary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(AppTheme.active.color.opacity(LauncherLayout.selectionOpacity))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension ClipboardPanelController {
    private func closeForPaste(_ paste: @escaping @MainActor () -> Void) {
        close(preservingAuthorizedPaste: true, afterHidden: PasteController.pasteAfterClosing(paste))
    }

    func pasteSelection(style: PasteStyle = .standard) {
        AppLockController.shared.checkIdleExpiry()
        guard !AppLockController.shared.isLocked, let row = model.focused else { return }
        paste(row, style: style)
    }

    func paste(_ row: ClipboardPanelRow, style: PasteStyle = .standard, useSelection: Bool = true) {
        guard let auth = AppLockController.shared.authorizePaste() else { return }
        let caret = model.caret
        let onCopied = prepareCopyFeedback(for: row, playsSound: false)
        guard let clip = row.clip else {
            closeForPaste {
                guard auth.isValid else { return }
                caret?.accept(row, false, onCopied)
            }
            return
        }
        let clips = clipsForAction(clip, useSelection: useSelection)
        switch style {
        case .standard, .alternate:
            let app = previousApp
            let dispatch = caret?.makeDispatchGuard()
            let flipDefault = style == .alternate
            let policy = settings.cleanPastePolicy
            closeForPaste { [store, permission] in
                guard auth.isValid else { return }
                if clips.count > 1 {
                    PasteController.pasteMultiple(clips, store: store, axPermission: permission, previousApp: app,
                                                  aroundDispatch: dispatch, alternatePolicy: flipDefault ? policy : nil,
                                                  authorization: auth, onCopied: onCopied)
                } else {
                    PasteController.paste(clip, store: store, policy: policy, flipDefault: flipDefault,
                                          axPermission: permission, previousApp: app, aroundDispatch: dispatch,
                                          authorization: auth, onCopied: onCopied)
                }
            }
        case .plain:
            pastePlain(clips, authorization: auth, onCopied: onCopied)
        }
    }

    private func pastePlain(_ clips: [ClipboardItem], authorization: AppLockController.PasteAuthorization,
                            onCopied: @escaping @MainActor () -> Void) {
        guard !clips.isEmpty, authorization.isValid else { return }
        work?.cancel()
        work = Task { @MainActor [weak self, store] in
            var parts: [String] = []
            for clip in clips {
                let text = await store.pasteAsTextContent(for: clip)
                guard !Task.isCancelled, let self, authorization.isValid else { return }
                guard let text, !text.isEmpty else {
                    work = nil
                    notice(clips.count == 1 ? "This clip has no text" : "Some selected clips have no text")
                    return
                }
                parts.append(text)
            }
            guard let self, authorization.isValid else { return }
            work = nil
            let expiring = clips.first.flatMap { $0.expiration == nil ? nil : $0 }
            pasteText(parts.joined(separator: "\n"), authorization: authorization, onCopied: onCopied,
                      expiring: expiring) { store.moveToTop(clips) }
        }
    }

    func pasteText(_ text: String, from row: ClipboardPanelRow? = nil,
                   authorization: AppLockController.PasteAuthorization? = nil,
                   onCopied: (@MainActor () -> Void)? = nil, expiring: ClipboardItem? = nil,
                   onSuccess: (@MainActor () -> Void)? = nil) {
        guard let auth = authorization ?? AppLockController.shared.authorizePaste(), auth.isValid else { return }
        let app = previousApp
        let dispatch = model.caret?.makeDispatchGuard()
        let feedback = onCopied ?? (row ?? model.focused).map { prepareCopyFeedback(for: $0, playsSound: false) }
        closeForPaste { [store, permission] in
            guard auth.isValid else { return }
            PasteController.pasteText(text, axPermission: permission, previousApp: app, aroundDispatch: dispatch,
                                      authorization: auth, onCopied: feedback,
                                      expiring: expiring.map { (store, $0) }, onSuccess: onSuccess)
        }
    }

    func copySelection() {
        AppLockController.shared.checkIdleExpiry()
        guard !AppLockController.shared.isLocked, let row = model.focused else { return }
        copy(row)
    }

    private func copy(_ row: ClipboardPanelRow) {
        guard let auth = AppLockController.shared.authorizePaste() else { return }
        let onCopied = prepareCopyFeedback(for: row)
        guard let item = row.clip else {
            let caret = model.caret
            close(preservingAuthorizedPaste: true, afterHidden: {
                guard auth.isValid else { return }
                caret?.accept(row, true, onCopied)
            })
            return
        }
        let items = clipsForAction(item)
        let screen = window?.screen
        if items.count == 1 {
            PasteController.copyToClipboard(item, store: store, authorization: auth) { [hud] (copied: Bool) in
                if copied { onCopied() }
                hud.show(.init(message: copied ? "Copied" : "Could not copy the clip"), on: screen)
            }
        } else {
            PasteController.copyMultipleToClipboard(items, store: store, authorization: auth) { [hud] (copied: Bool) in
                if copied { onCopied() }
                hud.show(.init(message: copied ? "Copied \(items.count) clips" : "Could not copy the clips"), on: screen)
            }
        }
    }

    func prepareCopyFeedback(for row: ClipboardPanelRow, playsSound: Bool = true) -> @MainActor () -> Void {
        let rect = visibleRowRect(row.id)?.insetBy(dx: ClipboardPanelLayout.rowInset, dy: 0)
        let maxPixel = model.grid ? ClipboardPanelLayout.gridThumbnailPixels : ClipboardPanelLayout.rowThumbnailPixels
        return hub.prepareCopyFeedback(from: window, row: rect, playsSound: playsSound) {
            HStack(spacing: Space.md) {
                ClipboardPanelIcon(row: row, store: store, maxPixel: maxPixel)
                    .frame(width: ClipboardPanelLayout.iconSize, height: ClipboardPanelLayout.iconSize)
                Text(row.title)
                    .font(.system(size: TypeScale.body,
                                  design: row.clip?.kind.isCode == true ? .monospaced : .default))
                    .lineLimit(1)
            }
        }
    }

    private func clipsForAction(_ clip: ClipboardItem, useSelection: Bool = true) -> [ClipboardItem] {
        guard clip.expiration == nil, useSelection, model.selection.selectedIDs.contains(clip.id) else { return [clip] }
        return model.selectedClips.filter { $0.expiration == nil }
    }

    func actions(for row: ClipboardPanelRow) -> [ClipboardPanelAction] {
        guard let item = row.clip else {
            return [
                .init(title: "Paste", symbol: "arrow.turn.down.left", keys: ["↵"]) { [weak self] in self?.paste(row) },
                .init(title: "Copy", symbol: "doc.on.doc", keys: ["⌘", "C"]) { [weak self] in self?.copy(row) }
            ]
        }

        var actions: [ClipboardPanelAction] = [
            .init(title: "Paste", symbol: "arrow.turn.down.left", keys: ["↵"]) { [weak self] in self?.paste(row) },
            .init(title: "Copy", symbol: "doc.on.doc", keys: ["⌘", "C"]) { [weak self] in self?.copy(row) }
        ]
        if item.canPasteAsText {
            actions.append(.init(title: "Paste as Plain Text", symbol: "text.alignleft", keys: ["⌥", "↵"]) { [weak self] in
                self?.paste(row, style: .plain)
            })
        }
        let deleteAction = ClipboardPanelAction(title: "Delete", symbol: "trash", keys: ["⌘", "⌫"], destructive: true) {
            [weak self] in self?.delete(item)
        }
        if item.expiration != nil {
            actions.append(.init(title: "Keep", symbol: "tray.and.arrow.down", keys: ["⌘", "K"]) { [weak self] in
                self?.keep(item)
            })
            return actions + [deleteAction]
        }
        if item.type == .text {
            let alternate = settings.cleanPastePolicy.cleansByDefault(item) ? "Paste Original" : "Paste Cleaned"
            actions.append(.init(title: alternate, symbol: "arrow.left.arrow.right", keys: ["⇧", "↵"]) { [weak self] in
                self?.paste(row, style: .alternate)
            })
            actions += transforms(for: item)
            actions.append(.init(title: "Edit Text…", symbol: "pencil") { [weak self] in self?.edit(item) })
        }
        actions += rewrites(for: item)
        actions += [
            .init(title: ClipActionCopy.pin(isPinned: item.isPinned), symbol: item.isPinned ? "pin.slash" : "pin",
                  keys: ["⌘", "P"]) { [weak self] in self?.store.togglePin(for: item) },
            .init(title: ClipActionCopy.bookmark(isBookmarked: item.isBookmarked), symbol: "bookmark",
                  keys: ["⌘", "B"]) { [weak self] in self?.store.toggleBookmark(for: item) },
            .init(title: "Add Tag…", symbol: "tag", keys: ["⌘", "T"]) { [weak self] in self?.addTag(to: item) }
        ]
        actions += auxiliaryActions(for: item)
        actions.append(deleteAction)
        return actions
    }

    private func transforms(for item: ClipboardItem) -> [ClipboardPanelAction] {
        let deterministic = item.isFileBacked
            ? PasteTextTransform.allCases : PasteTextTransform.available(for: item.textContent ?? "")
        var actions = deterministic.filter { $0 != .plainText }.map { (transform: PasteTextTransform) -> ClipboardPanelAction in
            .init(title: transform.action.title, symbol: "textformat") { [weak self] in
                self?.loadText(item) { [weak self] (text: String) in
                    guard let self, let result = transform.apply(to: text) else {
                        self?.notice("Could not transform the clip")
                        return
                    }
                    self.pasteText(result, from: .clip(item))
                }
            }
        }
        if FoundationModelEnricher.isAvailable {
            actions += TextTransform.allCases.map { (transform: TextTransform) -> ClipboardPanelAction in
                .init(title: transform.label, symbol: transform.symbol) { [weak self] in
                    guard let self, let auth = AppLockController.shared.authorizePaste() else { return }
                    let target = previousApp
                    let dispatch = model.caret?.makeDispatchGuard()
                    let onCopied = prepareCopyFeedback(for: .clip(item), playsSound: false)
                    closeForPaste { [store, permission] in
                        guard auth.isValid else { return }
                        PasteController.pasteTransformed(item, as: transform, store: store, axPermission: permission,
                                                         previousApp: target, aroundDispatch: dispatch,
                                                         authorization: auth, onCopied: onCopied)
                    }
                }
            }
        }
        return actions
    }

    private func rewrites(for item: ClipboardItem) -> [ClipboardPanelAction] {
        guard allowsRewrite(item) else { return [] }
        return LauncherAIRewrite.allCases.map { (rewrite: LauncherAIRewrite) -> ClipboardPanelAction in
            .init(title: rewrite.action.title, symbol: "sparkles") { [weak self] in self?.rewrite(item, using: rewrite) }
        }
    }

    private func auxiliaryActions(for item: ClipboardItem) -> [ClipboardPanelAction] {
        var actions: [ClipboardPanelAction] = []
        if item.canPasteAsText && settings.isToolEnabled(.launcher) && settings.isToolEnabled(.snippets) {
            actions.append(.init(title: "Save as Snippet…", symbol: "text.quote") { [weak self] in self?.saveSnippet(item) })
        }
        if let account = settings.syncRoute == .yourServer ? appStatus.serverSync : nil {
            let phones = account.phoneTargets(for: item)
            actions += phones.map { (phone: SyncDeviceRecord) -> ClipboardPanelAction in
                let title = phones.count == 1 ? ClipPhoneAction.title : "\(ClipPhoneAction.title) · \(phone.name.value)"
                return .init(title: title, symbol: "iphone", identity: phone.id.base64EncodedString()) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor [weak self, store] in
                        let result = await ClipPhoneAction.send(item, to: phone.id, store: store, account: account)
                        self?.notice(result.message)
                    }
                }
            }
            if account.canShare(item) {
                actions += ClipShareChoice.allCases.map { (choice: ClipShareChoice) -> ClipboardPanelAction in
                    .init(title: choice.title, symbol: "link") { [weak self] in
                        guard let self else { return }
                        Task { @MainActor [weak self, store] in
                            let result = await ClipShareAction.share(item, choice: choice, store: store, account: account)
                            self?.notice(result.message)
                        }
                    }
                }
            }
        }
        if let open = ClipSourceAction.action(for: item, store: store, onNotice: { [weak self] (message: String) in
            self?.notice(message)
        }) {
            actions.append(.init(title: ClipSourceAction.title, symbol: ClipSourceAction.symbol, run: open))
        }
        if item.type == .image { actions += imageActions(for: item) }
        actions += item.aiTags.filter { !item.tags.contains($0) }.map { (tag: String) -> ClipboardPanelAction in
            .init(title: "Add “\(tag)” Tag", symbol: "tag") { [weak self] in self?.store.addTag(tag, to: item) }
        }
        if !settings.capturePaused && !isSequenceActive() {
            actions.append(.init(title: "Start Paste Sequence", symbol: "list.number") { [weak self] in
                guard let self else { return }
                let target = previousApp
                close { [startSequence] in
                    target?.activate()
                    startSequence()
                }
            })
        }
        return actions
    }

    private func imageActions(for item: ClipboardItem) -> [ClipboardPanelAction] {
        var actions = [ClipboardPanelAction(title: "Save Image…", symbol: "arrow.down.to.line", keys: ["⌘", "S"]) {
            [weak self] in self?.detail.saveImageToDisk(item)
        }]
        let selected = clipsForAction(item)
        if selected.count > 1 && selected.allSatisfy({ $0.type == .image }) {
            actions.append(.init(title: "Save Selected Images…", symbol: "arrow.down.to.line") { [weak self] in
                self?.exportImages(selected)
            })
        }
        if let text = item.recognizedText {
            actions.append(.init(title: "Copy Extracted Text", symbol: "doc.on.doc") { [weak self] in
                guard let self else { return }
                let onCopied = prepareCopyFeedback(for: .clip(item))
                if detail.copyExtractedText(text) { onCopied() }
                else { notice("Could not copy the extracted text") }
            })
        } else {
            actions.append(.init(title: "Extract Text from Image", symbol: "text.viewfinder") { [weak self] in
                self?.extractText(from: item)
            })
        }
        return actions
    }

    func notice(_ message: String) {
        hud.show(.init(message: message), on: window?.screen)
    }

    func runSwipe(_ action: ClipboardPanelSwipe.Action, id: UUID) {
        closeSwipe()
        guard let item = model.clips.first(where: { $0.id == id }) else { return }
        switch action {
        case .delete: delete(item, useSelection: false)
        case .pin:
            if item.expiration != nil { keep(item, pinned: true) }
            else { store.togglePin(for: item) }
        }
    }

    func keep(_ item: ClipboardItem, pinned: Bool = false) {
        Task { [weak self, store] in
            guard await store.keepExpiring(item, pinned: pinned) else {
                self?.notice("Could not keep the clip")
                return
            }
            self?.model.reconcile()
            if pinned { Feedback.emit(.pin) }
        }
    }

    private func delete(_ item: ClipboardItem, useSelection: Bool = true) {
        let items = clipsForAction(item, useSelection: useSelection)
        store.deleteItems(items)
        guard let pending = store.pendingDeletion else { return }
        let undoWindow = Duration.seconds(PendingDeletePolicy.undoWindowSeconds)
        model.reconcile()
        deleteCommit?.cancel()
        deleteCommit = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: undoWindow)
            } catch is CancellationError {
                return
            } catch {
                Log.store.error("Could not wait to commit clip deletion: \(error.localizedDescription)")
            }
            guard let self, store.pendingDeletion?.id == pending.id else { return }
            store.commitPendingDeleteIfNeeded()
        }
        hud.show(.init(message: PendingDeletePolicy.deletedMessage(count: pending.items.count), undo: { [weak self] () -> Bool in
            guard let self, let current = store.pendingDeletion else { return false }
            let originalIDs = Set(pending.items.map(\.id))
            guard current.items.contains(where: { originalIDs.contains($0.id) }) else { return false }
            deleteCommit?.cancel()
            deleteCommit = nil
            return store.undoPendingDelete()
        }), on: window?.screen, holdTime: undoWindow, preservesUndoOnWindowOpen: true)
    }

    private func loadText(_ item: ClipboardItem, use: @escaping @MainActor (String) -> Void) {
        guard let auth = AppLockController.shared.authorizePaste() else { return }
        work?.cancel()
        work = Task { @MainActor [weak self, store] in
            let text = await store.pasteAsTextContent(for: item)
            guard !Task.isCancelled, let self, auth.isValid else { return }
            work = nil
            guard let text else { notice("This clip has no text"); return }
            use(text)
        }
    }

    private func saveSnippet(_ item: ClipboardItem) {
        loadText(item) { [weak self] (text: String) in
            guard let self else { return }
            let request = LauncherSnippetRequest(store: store, text: text, target: previousApp)
            dismiss()
            NotificationCenter.default.post(name: LauncherSnippetRequest.notification, object: request)
        }
    }

    private func edit(_ item: ClipboardItem) {
        loadText(item) { [weak self] (text: String) in
            guard let self else { return }
            model.select(.clip(item))
            model.editorClip = item
            model.editor = text
            focusPreview()
        }
    }

    func saveEdit() {
        guard let item = model.editorClip, let text = model.editor else { return }
        work?.cancel()
        work = Task { @MainActor [weak self, store] in
            let result = await store.editText(text, in: item)
            guard !Task.isCancelled, let self else { return }
            work = nil
            guard result else { notice("Could not save the edit"); return }
            model.editor = nil
            model.editorClip = nil
            focusFilter()
        }
    }

    private func addTag(to item: ClipboardItem) {
        model.select(.clip(item))
        detail.tagInputText = ""
        model.isEditingTag = true
        focusPreview()
    }

    func finishTag(for item: ClipboardItem, save: Bool) {
        if save { detail.commitTag(to: item) }
        else { detail.cancelTagInput() }
        model.isEditingTag = false
        focusFilter()
    }

    private func allowsRewrite(_ item: ClipboardItem) -> Bool {
        let provider = settings.launcherAI.provider
        guard settings.isToolEnabled(.ai), provider != .off, item.canPasteAsText,
              LauncherClipExclusions(settings.excludedBundleIDs).allows(item) else { return false }
        if provider == .ownService {
            return !CloudKitSyncService.isKeptLocalOnly(item, containerIdentifier: ClipboardController.cloudContainerID)
                && (appStatus.serverSync?.allowsOffDeviceTransfer(of: item) ?? true)
        }
        return true
    }

    private func rewrite(_ item: ClipboardItem, using rewrite: LauncherAIRewrite) {
        model.select(.clip(item))
        model.rewriteClipID = item.id
        model.rewriteResult = .working("")
        showPreview()
        work?.cancel()
        work = Task { @MainActor [weak self, store] in
            let text = await store.pasteAsTextContent(for: item)
            guard let self, !Task.isCancelled else { return }
            do {
                guard let text, allowsRewrite(item), store.items.contains(item),
                      store.pendingDeletion?.items.contains(where: { $0.id == item.id }) != true else {
                    throw LauncherAIError("Could not use the clip’s text.")
                }
                let provider = try settings.launcherAI.makeProvider()
                let cloud = provider is ChatCompletionsLauncherAI
                let outbound = LauncherOutbound.prepare(text, cloud: cloud, hideSecrets: settings.launcherAI.hideSecrets)
                let request = rewrite.request(for: outbound.text)
                model.rewriteHiddenCount = outbound.hiddenCount
                model.rewriteMeter = .sent(request.instructions + "\n" + outbound.text, provider: provider)
                try await provider.stream(request) { [weak self] (partial: String) in
                    guard !Task.isCancelled else { return }
                    self?.model.rewriteResult = .working(outbound.restore(partial))
                }
                try Task.checkCancellation()
                guard let rewritten = model.rewriteResult?.text, !rewritten.allSatisfy(\.isWhitespace) else {
                    throw LauncherAIError("The model returned no text.")
                }
                model.rewriteResult = .ready(rewritten)
                work = nil
            } catch is CancellationError {
                return
            } catch {
                let message = (error as? LauncherAIError)?.message ?? "The model could not complete the rewrite."
                model.rewriteResult = .failed(message)
                work = nil
            }
        }
    }

    private func extractText(from item: ClipboardItem) {
        model.select(.clip(item))
        showPreview()
        work?.cancel()
        work = Task { @MainActor [weak self] in
            guard let self else { return }
            await detail.extractTextFromClip(item)
            if !Task.isCancelled { work = nil }
        }
    }

    private func exportImages(_ items: [ClipboardItem]) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.title = "Select Folder to Save Images"
        panel.beginSheetModal(for: window) { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK, let self, let folder = panel.url else { return }
            do {
                try store.exportImages(items, to: folder)
            } catch {
                Log.app.error("Could not export images: \(error.localizedDescription)")
                notice("Could not save all selected images")
            }
        }
    }
}
