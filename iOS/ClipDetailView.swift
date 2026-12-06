// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit

@MainActor
final class ClipLeaveBridge {
    var isDirty = false
    var handler: ((@escaping () -> Void) -> Void)?

    func request(_ proceed: @escaping () -> Void) {
        if isDirty, let handler {
            handler(proceed)
        } else {
            proceed()
        }
    }
}

struct ClipDetailView: View {
    let item: ClipboardItem
    var store: ClipStore
    var settings: IOSSettings? = nil
    var syncRuntime: IOSAppRuntime? = nil
    var leaveBridge: ClipLeaveBridge? = nil
    var onCreatedCopy: ((ClipboardItem) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var model: ClipDetailContentModel
    @State private var draftText = ""
    @State private var loadedOriginalText = ""
    @State private var loadedRevision: ClipStore.ClipTextPayloadRevision?
    @State private var isLoadingText = false
    @State private var textLoadFailed = false
    @State private var isSaving = false
    @State private var showConflictAlert = false
    @State private var showRichCopyAlert = false
    @State private var localOCR: String?
    @State private var isExtracting = false
    @State private var foundNoText = false
    @State private var newTag = ""
    @State private var statusBanner: String?
    @State private var statusIsError = false
    @State private var statusBannerTask: Task<Void, Never>?
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @State private var pendingShareWarning: String?
    @State private var shareTask: Task<Void, Never>?
    @State private var shareLinkTask: Task<Void, Never>?
    @State private var showLeavePrompt = false
    @State private var pendingLeave: (() -> Void)?

    init(
        item: ClipboardItem,
        store: ClipStore,
        settings: IOSSettings? = nil,
        syncRuntime: IOSAppRuntime? = nil,
        leaveBridge: ClipLeaveBridge? = nil,
        onCreatedCopy: ((ClipboardItem) -> Void)? = nil
    ) {
        self.item = item
        self.store = store
        self.settings = settings
        self.syncRuntime = syncRuntime
        self.leaveBridge = leaveBridge
        self.onCreatedCopy = onCreatedCopy
        _model = State(wrappedValue: ClipDetailContentModel(store: store))
    }

    private var current: ClipboardItem { store.items.first { $0.id == item.id } ?? item }
    private var currentTextRevision: ClipStore.ClipTextPayloadRevision { .init(current) }
    private var hapticsEnabled: Bool { settings?.hapticsEnabled ?? true }
    private var canEditText: Bool { current.type == .text && !current.isTruncated }
    private var hasRichFormatting: Bool { current.hasRichContent || current.richFilename != nil }
    private var isDirty: Bool {
        canEditText && loadedRevision != nil && draftText != loadedOriginalText
    }

    private var hasUnsavedEdits: Bool {
        isDirty && !draftText.allSatisfy(\.isWhitespace)
    }

    private var showsSavedClipActions: Bool {
        canEditText && loadedRevision != nil && !textLoadFailed
    }
    private var canShareLink: Bool {
        guard !current.isTruncated,
              settings?.syncRoute == .yourServer,
              let account = syncRuntime?.serverSync else { return false }
        return account.canShare(current)
    }
    private var tagSuggestions: [String] {
        TagSuggestions.suggestions(forInput: newTag, in: store.allTags, excluding: current.tags)
    }
    private var ocrText: String? { current.recognizedText ?? localOCR }
    private var canExtract: Bool { current.type == .image && model.previewImage != nil && ocrText == nil }

    var body: some View {
        Form {
            contentSection
            if let ocr = ocrText {
                Section("Extracted text") {
                    Text(ocr)
                        .font(.yank(.body))
                        .textSelection(.enabled)
                }
            } else if foundNoText {
                Section {
                    Text(Self.noTextFoundMessage)
                        .font(.yank(.footnote))
                        .foregroundStyle(.secondary)
                }
            }
            tagsSection
            actionsSection
        }
        .navigationTitle(canEditText ? "Edit" : current.kind.label.capitalized)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .overlay(alignment: .top) {
            if let statusBanner {
                FeedbackCapsule(
                    message: statusBanner,
                    symbol: statusIsError ? "exclamationmark.triangle" : "checkmark",
                    isError: statusIsError
                )
                .padding(.top, Space.md)
                .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .background(NavigationPopGate(blocked: isDirty))
        .navigationBarBackButtonHidden(isDirty)
        .sheet(isPresented: $showShare) { ShareSheet(items: shareItems) }
        .confirmationDialog(
            "Incomplete Clip",
            isPresented: Binding(
                get: { pendingShareWarning != nil },
                set: { if !$0 { pendingShareWarning = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Share Preview") {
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
        .alert("Clip Updated Elsewhere", isPresented: $showConflictAlert) {
            Button("Save as New Copy") {
                Task { await saveAsPlainTextCopy() }
            }
            Button("Load Latest", role: .destructive) {
                Task { await loadContent() }
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("This clip changed on another device while you were editing. Save your changes as a new copy or load the latest version.")
        }
        .alert("Formatted Clip", isPresented: $showRichCopyAlert) {
            Button("Save Plain-Text Copy") {
                Task { await saveAsPlainTextCopy() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clip has formatting that cannot be preserved here. Saving creates a new plain-text copy and keeps the formatted original.")
        }
        .animation(IOSMotion.snappy(reduceMotion), value: statusBanner)
        .animation(IOSMotion.state(reduceMotion), value: ocrText)
        .animation(IOSMotion.state(reduceMotion), value: foundNoText)
        .task(id: item.id) { await loadContent() }
        .confirmationDialog("Save changes?", isPresented: $showLeavePrompt, titleVisibility: .visible) {
            if hasUnsavedEdits {
                Button(hasRichFormatting ? "Save Copy" : "Save") {
                    let proceed = pendingLeave
                    pendingLeave = nil
                    Task {
                        if hasRichFormatting {
                            await saveAsPlainTextCopy(then: proceed)
                        } else {
                            await saveEdit(then: proceed)
                        }
                    }
                }
            }
            Button("Discard", role: .destructive) {
                draftText = loadedOriginalText
                leaveNow()
            }
            Button("Keep Editing", role: .cancel) {
                pendingLeave = nil
            }
        } message: {
            Text(hasUnsavedEdits ? "This clip has unsaved changes." : "This clip has changes that cannot be saved.")
        }
        .onChange(of: isDirty) { _, dirty in
            leaveBridge?.isDirty = dirty
        }
        .onAppear {
            leaveBridge?.isDirty = isDirty
            leaveBridge?.handler = { proceed in
                pendingLeave = proceed
                showLeavePrompt = true
            }
        }
        .onDisappear {
            leaveBridge?.handler = nil
            leaveBridge?.isDirty = false
        }
        .onChange(of: currentTextRevision) { _, updated in
            guard canEditText, !isSaving, !isDirty, loadedRevision != nil, loadedRevision != updated else { return }
            Task { await loadContent() }
        }
    }

    private func leaveNow() {
        let proceed = pendingLeave
        pendingLeave = nil
        showLeavePrompt = false
        proceed?()
    }

    private func askToLeave(_ proceed: @escaping () -> Void) {
        guard isDirty else {
            proceed()
            return
        }
        pendingLeave = proceed
        showLeavePrompt = true
    }

    @ViewBuilder private var contentSection: some View {
        Section {
            switch current.type {
            case .text:
                if canEditText {
                    if textLoadFailed {
                        VStack(alignment: .leading, spacing: Space.md) {
                            Label("Couldn’t load the full text.", systemImage: "exclamationmark.triangle")
                                .font(.yank(.subheadline, weight: .semibold))
                                .foregroundStyle(Color.yankDanger)
                            Button("Try Again") {
                                Task { await loadContent() }
                            }
                            .buttonStyle(.bordered)
                            if let preview = current.textContent, !preview.isEmpty {
                                Divider()
                                Text("Preview only")
                                    .font(.yank(.caption, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Text(preview)
                                    .font(current.kind.isCode ? .system(.body, design: .monospaced) : .yank(.body))
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, Space.xs)
                    } else if isLoadingText && loadedRevision == nil {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else {
                        TextEditor(text: $draftText)
                            .font(current.kind.isCode ? .system(.body, design: .monospaced) : .yank(.body))
                            .frame(minHeight: 160)
                            .disabled(loadedRevision == nil || isSaving)
                            .accessibilityLabel("Clip text")
                    }
                } else {
                    VStack(alignment: .leading, spacing: Space.sm) {
                        Text(current.textContent ?? "")
                            .font(current.kind.isCode ? .system(.body, design: .monospaced) : .yank(.body))
                            .textSelection(.enabled)
                        if current.isTruncated {
                            Text(ClipActionCopy.tooLargeNote(sizeText: model.formattedBytes(current.originalSizeBytes ?? 0)))
                                .font(.yank(.footnote))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .image:
                if let previewImage = model.previewImage {
                    Image(uiImage: previewImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                        .accessibilityLabel(current.imageAccessibilityLabel)
                } else if model.imageLoadFailed {
                    VStack(alignment: .leading, spacing: Space.sm) {
                        Label("Couldn’t load this image.", systemImage: "exclamationmark.triangle")
                            .font(.yank(.subheadline, weight: .semibold))
                            .foregroundStyle(Color.yankDanger)
                        Button("Try Again") {
                            Task { await loadContent() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, Space.xs)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 140)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: Space.xs) {
                if canEditText && hasRichFormatting && !textLoadFailed {
                    Text("Formatted clip — saving creates a plain-text copy and keeps the original.")
                }
                if let meta = metadataSummary {
                    Text(meta)
                }
            }
        }
    }

    private var metadataSummary: String? {
        var parts: [String] = []
        if let source = current.sourceApp, !source.isEmpty { parts.append(source) }
        parts.append(current.relativeAge)
        if let size = model.itemSize, size > 0 { parts.append(model.formattedBytes(size)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var tagsSection: some View {
        Section("Tags") {
            if !current.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(current.tags, id: \.self) { tag in
                            TagChip(label: tag, onRemove: { store.removeTag(tag, from: current) })
                        }
                    }
                    .padding(.vertical, Space.xxs)
                }
            }
            HStack(spacing: Space.sm) {
                TextField("Add tag", text: $newTag)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit(addTag)
                Button("Add", action: addTag)
                    .disabled(TagNormalization.normalize(newTag).isEmpty)
            }
            if !tagSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(tagSuggestions, id: \.self) { tag in
                            Button {
                                store.addTag(tag, to: current)
                                newTag = ""
                            } label: {
                                TagChip(label: tag, displayPrefix: "#")
                            }
                            .buttonStyle(.plain)
                            .frame(minHeight: ControlTarget.touch)
                            .accessibilityLabel("Add \(tag)")
                            .accessibilityHint("Add tag")
                        }
                    }
                    .padding(.vertical, Space.xxs)
                }
            }
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                copyClip()
            } label: {
                Label(showsSavedClipActions ? "Copy Saved Clip" : "Copy", systemImage: "doc.on.doc")
            }
            Button {
                IOSMotion.lightImpact(enabled: hapticsEnabled)
                store.togglePin(current)
            } label: {
                Label(current.isPinned ? "Unpin" : "Pin", systemImage: current.isPinned ? "pin.slash" : "pin")
            }
            Button {
                IOSMotion.lightImpact(enabled: hapticsEnabled)
                store.toggleBookmark(current)
            } label: {
                Label(
                    ClipActionCopy.bookmark(isBookmarked: current.isBookmarked),
                    systemImage: current.isBookmarked ? "bookmark.slash" : "bookmark"
                )
            }
            if canExtract {
                Button {
                    Task { await extract() }
                } label: {
                    Label(isExtracting ? "Extracting…" : "Extract Text", systemImage: "text.viewfinder")
                }
                .disabled(isExtracting)
            }
            Button {
                shareClip()
            } label: {
                Label(showsSavedClipActions ? "Share Saved Clip" : "Share", systemImage: "square.and.arrow.up")
            }
            if canShareLink {
                Button {
                    shareLink(.oneView)
                } label: {
                    Label("Share Link", systemImage: "link")
                }
                Menu {
                    Button("1 day") { shareLink(.day) }
                    Button("7 days") { shareLink(.week) }
                } label: {
                    Label("Other Limits", systemImage: "clock")
                }
            }
            Button(role: .destructive) {
                IOSMotion.warningFeedback(enabled: hapticsEnabled)
                store.delete(current)
                dismiss()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if isDirty {
            ToolbarItem(placement: .cancellationAction) {
                Button("Back") { askToLeave { dismiss() } }
            }
        }
        if hasUnsavedEdits {
            ToolbarItem(placement: .confirmationAction) {
                Button(hasRichFormatting ? "Save Copy" : "Save") {
                    Task {
                        if hasRichFormatting {
                            await saveAsPlainTextCopy()
                        } else {
                            await saveEdit()
                        }
                    }
                }
                .disabled(isSaving)
            }
        }
    }

    private static let noTextFoundMessage = "Couldn't read any text from this image."

    private func loadContent() async {
        let targetItem = current
        let targetID = targetItem.id
        let targetRevision = ClipStore.ClipTextPayloadRevision(targetItem)

        loadedRevision = nil
        loadedOriginalText = ""
        draftText = ""
        textLoadFailed = false
        isLoadingText = canEditText

        await model.load(targetItem)
        guard !Task.isCancelled, item.id == targetID else { return }

        guard targetItem.type == .text, !targetItem.isTruncated else {
            isLoadingText = false
            return
        }

        let loaded = await store.fullText(for: targetItem)
        guard !Task.isCancelled, item.id == targetID else { return }
        isLoadingText = false

        guard let full = loaded else {
            textLoadFailed = true
            return
        }
        loadedOriginalText = full
        draftText = full
        loadedRevision = targetRevision
    }

    private func saveEdit(then proceed: (() -> Void)? = nil) async {
        guard hasUnsavedEdits, let expectedRevision = loadedRevision else { return }
        let submittedText = draftText
        let targetID = expectedRevision.id
        isSaving = true
        defer { isSaving = false }

        let result = await store.editText(submittedText, clipID: targetID, expectedRevision: expectedRevision)
        guard !Task.isCancelled, item.id == targetID else { return }

        switch result {
        case .saved(let updatedRevision):
            loadedOriginalText = submittedText
            loadedRevision = updatedRevision
            IOSMotion.lightImpact(enabled: hapticsEnabled)
            UIAccessibility.post(notification: .announcement, argument: "Saved")
            showBanner("Saved")
            proceed?()
        case .savedCopy(let copy):
            handleSavedCopy(copy)
        case .conflict:
            IOSMotion.warningFeedback(enabled: hapticsEnabled)
            showConflictAlert = true
        case .requiresPlainTextCopy:
            IOSMotion.warningFeedback(enabled: hapticsEnabled)
            showRichCopyAlert = true
        case .unavailable, .failed:
            IOSMotion.warningFeedback(enabled: hapticsEnabled)
            UIAccessibility.post(notification: .announcement, argument: "Could not save edit")
            showBanner("Could not save edit", isError: true)
        }
    }

    private func saveAsPlainTextCopy(then proceed: (() -> Void)? = nil) async {
        guard hasUnsavedEdits else { return }
        let submittedText = draftText
        let sourceItem = current
        isSaving = true
        defer { isSaving = false }

        let result = await store.saveEditedPlainTextCopy(submittedText, basedOn: sourceItem)
        guard !Task.isCancelled, item.id == sourceItem.id else { return }

        switch result {
        case .savedCopy(let copy):
            handleSavedCopy(copy)
            proceed?()
        default:
            IOSMotion.warningFeedback(enabled: hapticsEnabled)
            UIAccessibility.post(notification: .announcement, argument: "Could not save copy")
            showBanner("Could not save copy", isError: true)
        }
    }

    private func handleSavedCopy(_ copy: ClipboardItem) {
        IOSMotion.lightImpact(enabled: hapticsEnabled)
        UIAccessibility.post(notification: .announcement, argument: "Saved as plain-text copy")
        if let onCreatedCopy {
            onCreatedCopy(copy)
        } else {
            draftText = loadedOriginalText
            showBanner("Saved as copy")
        }
    }

    private func copyClip() {
        Task { @MainActor in
            let result = await store.copyToPasteboard(current)
            UIAccessibility.post(notification: .announcement, argument: result.announcement)
            if result.succeeded {
                IOSMotion.lightImpact(enabled: hapticsEnabled)
                showBanner(result.bannerMessage)
            } else {
                IOSMotion.warningFeedback(enabled: hapticsEnabled)
                showBanner(result.bannerMessage, isError: true)
            }
        }
    }

    private func shareClip() {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        shareTask?.cancel()
        shareTask = Task { @MainActor in
            let preparation = await store.prepareShareItems(for: [current])
            IOSAppLock.shared.checkExpiry()
            guard !Task.isCancelled,
                  !IOSAppLock.shared.isLocked,
                  IOSAppLock.shared.lockGeneration == generation else {
                return
            }
            guard !preparation.items.isEmpty else {
                IOSMotion.warningFeedback(enabled: hapticsEnabled)
                UIAccessibility.post(notification: .announcement, argument: "Clip could not be loaded to share")
                showBanner("Clip unavailable", isError: true)
                return
            }
            shareItems = preparation.items
            if let warning = preparation.warningMessage {
                pendingShareWarning = warning
            } else {
                showShare = true
            }
        }
    }

    private func shareLink(_ choice: ClipShareChoice) {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return }
        let generation = IOSAppLock.shared.lockGeneration
        shareLinkTask?.cancel()
        shareLinkTask = Task { @MainActor in
            let result = await IOSClipShareAction.share(
                current,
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
                IOSMotion.lightImpact(enabled: hapticsEnabled)
            } else {
                IOSMotion.warningFeedback(enabled: hapticsEnabled)
            }
            UIAccessibility.post(notification: .announcement, argument: result.message)
            showBanner(result.message, isError: !result.copied)
        }
    }

    private func addTag() {
        let tag = TagNormalization.normalize(newTag)
        guard !tag.isEmpty else { return }
        store.addTag(tag, to: current)
        withAnimation(IOSMotion.state(reduceMotion)) { newTag = "" }
    }

    private func extract() async {
        guard let cgImage = model.previewImage?.cgImage else { return }
        isExtracting = true
        foundNoText = false
        defer { isExtracting = false }
        if let text = await OCRService.shared.recognizeText(from: cgImage), ClipboardItem.isUsableOCRText(text) {
            store.setOCRText(text, for: current)
            withAnimation(IOSMotion.state(reduceMotion)) { localOCR = text }
            UIAccessibility.post(notification: .announcement, argument: "Extracted text")
        } else {
            withAnimation(IOSMotion.state(reduceMotion)) { foundNoText = true }
            UIAccessibility.post(notification: .announcement, argument: Self.noTextFoundMessage)
        }
    }

    private func showBanner(_ text: String, isError: Bool = false) {
        statusBannerTask?.cancel()
        statusIsError = isError
        withAnimation(IOSMotion.snappy(reduceMotion)) { statusBanner = text }
        statusBannerTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_400))
            guard !Task.isCancelled else { return }
            if statusBanner == text {
                withAnimation(IOSMotion.state(reduceMotion)) { statusBanner = nil }
            }
        }
    }
}

@MainActor
@Observable
final class ClipDetailContentModel {
    var previewImage: UIImage?
    var imageLoadFailed = false
    var itemSize: Int?

    private let store: ClipStore

    private static let previewMaxPixel = 1_600

    init(store: ClipStore) { self.store = store }

    func load(_ item: ClipboardItem) async {
        previewImage = nil
        imageLoadFailed = false
        itemSize = store.itemSize(for: item)
        guard item.type == .image else { return }
        let loaded = await loadImage(item)
        guard !Task.isCancelled else { return }
        previewImage = loaded
        imageLoadFailed = loaded == nil
    }

    private func loadImage(_ item: ClipboardItem) async -> UIImage? {
        guard let url = store.blobURL(for: item) else { return nil }
        let cgImage = await ThumbnailCache.shared.loadThumbnail(for: item.id, at: url, maxPixel: Self.previewMaxPixel)
        return cgImage.map(UIImage.init)
    }

    func formattedBytes(_ bytes: Int) -> String {
        bytes.formatted(.byteCount(style: .file, allowedUnits: [.bytes, .kb, .mb]))
    }
}

private struct NavigationPopGate: UIViewControllerRepresentable {
    var blocked: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.blocked = blocked
        controller.apply()
    }

    final class Controller: UIViewController {
        var blocked = false

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }

        func apply() {
            navigationController?.interactivePopGestureRecognizer?.isEnabled = !blocked
        }
    }
}
