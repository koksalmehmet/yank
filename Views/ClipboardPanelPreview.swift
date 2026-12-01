// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

struct ClipboardPanelPreview: View {
    @Bindable var model: ClipboardPanelModel
    weak var controller: ClipboardPanelController?
    let detail: ClipDetailModel
    @FocusState private var tagFocused: Bool
    @State private var linkTitle: String?

    private static let contentLimit: CGFloat = 350
    private static let editorHeight: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            if AppLockController.shared.isLocked {
                EmptyView()
            } else if let editor = model.editor {
                editField(editor)
            } else if let result = model.rewriteResult {
                rewrite(result)
            } else if let row = model.focused {
                preview(row)
            }
        }
        .font(.system(size: TypeScale.body))
        .padding(Space.lg)
        .frame(width: ClipboardPanelLayout.previewWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(YankPanelMaterial(radius: Radius.lg, material: .popover))
        .transaction { $0.disablesAnimations = true }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            controller?.resizePreview(to: height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick Look preview")
        .task(id: model.focused?.clip) {
            linkTitle = nil
            guard let item = model.focused?.clip else {
                detail.reset()
                return
            }
            await detail.load(item)
            if case .link = item.kind,
               let archive = await model.store.richArchiveAsync(for: item),
               !Task.isCancelled {
                linkTitle = archive.capturedLinkTitle
            }
        }
    }

    @ViewBuilder
    private func preview(_ row: ClipboardPanelRow) -> some View {
        switch row {
        case let .clip(item):
            clip(item)
        case let .snippet(snippet):
            heading(snippet.name, symbol: "text.quote")
            previewText(snippet.text)
        case let .value(value):
            heading(value.title, symbol: "equal")
            if let detail = value.detail { Text(detail).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private func clip(_ item: ClipboardItem) -> some View {
        if case let .link(url) = item.kind {
            heading(linkTitle ?? model.store.clipSource(for: item.id)?.displayName ?? url.host() ?? item.excerpt,
                    symbol: "globe")
            Text(url.absoluteString)
                .font(.system(size: TypeScale.control))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
        } else if item.type == .image {
            image(item)
        } else {
            text(item)
        }
        if let app = item.sourceApp {
            let source = app.hasPrefix("From ") ? app : "Copied from \(app)"
            Text("\(source) · \(item.timestamp.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        if model.isEditingTag { tagField(for: item) }
        if !item.tags.isEmpty { tags(for: item) }
    }

    private func heading(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.system(size: TypeScale.input, weight: .semibold))
            .lineLimit(2)
    }

    private func previewText(_ text: String) -> some View {
        ViewThatFits(in: .vertical) {
            Text(text).textSelection(.enabled)
            ScrollView {
                Text(text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Self.contentLimit)
        }
        .frame(maxHeight: Self.contentLimit)
    }

    @ViewBuilder
    private func text(_ item: ClipboardItem) -> some View {
        if item.isFileBacked {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.sm) {
                    Text(detail.chunkedText.visibleText)
                        .textSelection(.enabled)
                    if detail.chunkedText.hasMore {
                        ProgressView().controlSize(.small)
                            .task(id: detail.chunkedText.visibleText.count) {
                                await detail.loadNextChunk(item)
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Self.contentLimit)
        } else {
            previewText(item.textContent ?? item.excerpt)
        }
        if item.isTruncated {
            Text(ClipActionCopy.tooLargeNote(sizeText: detail.formattedBytes(item.originalSizeBytes ?? 0)))
                .font(.system(size: TypeScale.control))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func image(_ item: ClipboardItem) -> some View {
        if let image = detail.previewImage {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: Self.contentLimit)
                .accessibilityLabel(item.imageAccessibilityLabel)
        } else {
            ClipThumbnail(item: item, store: model.store, contentMode: .fit)
                .frame(height: Self.contentLimit / 2)
        }
        if detail.isExtractingText {
            ProgressView().controlSize(.small).accessibilityLabel("Extracting text from image")
        } else if let recognized = item.recognizedText {
            previewText(recognized)
        } else if detail.noTextFoundItemID == item.id {
            Text(ClipDetailModel.noTextFoundMessage).foregroundStyle(.secondary)
        }
    }

    private func tags(for item: ClipboardItem) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: Space.xs) {
                ForEach(item.tags, id: \.self) { tag in
                    TagChip(label: tag, onRemove: { model.store.removeTag(tag, from: item) })
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func tagField(for item: ClipboardItem) -> some View {
        @Bindable var detail = self.detail
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                TextField("Tag name", text: $detail.tagInputText)
                    .focused($tagFocused)
                    .onSubmit { controller?.finishTag(for: item, save: true) }
                Button("Add") { controller?.finishTag(for: item, save: true) }
            }
            ScrollView(.horizontal) {
                HStack(spacing: Space.xs) {
                    ForEach(detail.suggestions(for: item), id: \.self) { tag in
                        TagChip(label: tag, onTap: {
                            detail.tagInputText = tag
                            controller?.finishTag(for: item, save: true)
                        })
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .task { tagFocused = true }
    }

    private func editField(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Edit Text").font(.system(size: TypeScale.input, weight: .semibold))
            TextEditor(text: Binding(get: { model.editor ?? text }, set: { model.editor = $0 }))
                .font(.system(size: TypeScale.body))
                .frame(height: Self.editorHeight)
                .accessibilityLabel("Clip text")
            HStack {
                Spacer()
                Button("Cancel") { controller?.dismissPreview() }
                Button("Save") { controller?.saveEdit() }
                    .disabled(model.editor?.allSatisfy(\.isWhitespace) != false)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder
    private func rewrite(_ result: LauncherAIResult) -> some View {
        if let text = result.text { previewText(text) }
        if let meter = model.rewriteMeter {
            LauncherTokenMeter(input: meter)
        }
        LauncherHiddenLabel(count: model.rewriteHiddenCount)
        if let status = result.status { Text(status).foregroundStyle(.secondary) }
        if case let .ready(text) = result {
            HStack {
                Spacer()
                Button("Copy") {
                    let onCopied = model.focused.flatMap { controller?.prepareCopyFeedback(for: $0) }
                    if PasteController.copyTextToClipboard(text) != nil {
                        onCopied?()
                        controller?.notice("Copied")
                    } else {
                        controller?.notice("Could not copy the rewrite")
                    }
                }
                Button("Paste") { controller?.pasteText(text) }
            }
        }
    }
}
