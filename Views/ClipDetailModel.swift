// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import SwiftUI

@MainActor
@Observable
final class ClipDetailModel {
    var previewImage: NSImage?
    var chunkedText = ChunkedTextPaging()
    var isExtractingText = false
    private(set) var noTextFoundItemID: UUID?
    var tagInputText = ""

    private let store: ClipboardStore
    private let previewMaxPixel = 1_200
    /// Identifies the extraction run whose result may still update the UI; `reset()` invalidates it.
    private var activeExtractionRun: UUID?

    static let noTextFoundMessage = "Couldn't read any text from this image."

    init(store: ClipboardStore) { self.store = store }

    func reset() {
        previewImage = nil
        chunkedText = ChunkedTextPaging()
        isExtractingText = false
        noTextFoundItemID = nil
        activeExtractionRun = nil
    }

    func load(_ item: ClipboardItem?) async {
        reset()
        guard let item = item else { return }
        chunkedText.begin(itemID: item.id)
        switch item.type {
        case .image:
            let image = await loadImage(item)
            // Discard previews that return after focus changes.
            guard !Task.isCancelled, chunkedText.itemID == item.id else { return }
            previewImage = image
        case .text:
            if item.isFileBacked {
                await loadInitialChunk(item)
            } else {
                chunkedText.showInline(item.textContent ?? "")
            }
        }
    }

    private func loadImage(_ item: ClipboardItem) async -> NSImage? {
        guard let url = store.blobURL(for: item) else { return nil }
        guard let cg = await ThumbnailCache.shared.loadThumbnail(for: item.id, at: url, maxPixel: previewMaxPixel) else {
            return nil
        }
        return NSImage(cgImage: cg, size: .zero)
    }

    private func loadInitialChunk(_ item: ClipboardItem) async {
        guard let request = chunkedText.firstRequest() else { return }
        await read(request, of: item)
    }

    func loadNextChunk(_ item: ClipboardItem) async {
        guard let request = chunkedText.nextRequest() else { return }
        await read(request, of: item)
    }

    private func read(_ request: ChunkedTextPaging.Request, of item: ClipboardItem) async {
        let textURL = store.blobURL(for: item)
        let page = await Task.detached(priority: .userInitiated) {
            ClipboardStore.textChunk(
                for: item,
                textURL: textURL,
                charCount: request.charCount,
                byteOffset: request.byteOffset
            )
        }.value
        chunkedText.apply(page, for: request.itemID, at: request.byteOffset)
    }

    func extractTextFromClip(_ item: ClipboardItem) async {
        guard let image = await loadImage(item), !Task.isCancelled,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        await extractText(from: item, image: cgImage)
    }

    private func extractText(from item: ClipboardItem, image: CGImage) async {
        let run = UUID()
        activeExtractionRun = run
        isExtractingText = true
        noTextFoundItemID = nil
        let text = await OCRService.shared.recognizeText(from: image)
        // Store the text even if focus moved on; only the UI state below is skipped for a stale run.
        store.setOCRText(text, for: item)
        guard activeExtractionRun == run else { return }
        activeExtractionRun = nil
        isExtractingText = false
        if text.map(ClipboardItem.isUsableOCRText) != true {
            noTextFoundItemID = item.id
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [.announcement: Self.noTextFoundMessage, .priority: NSAccessibilityPriorityLevel.high.rawValue]
            )
        }
    }

    func saveImageToDisk(_ item: ClipboardItem) {
        if let img = store.image(for: item) { PasteController.saveImageToDisk(img) }
        else { Log.app.error("Could not load the clip image for export.") }
    }

    func copyExtractedText(_ text: String) -> Bool {
        PasteController.copyTextToClipboard(text) != nil
    }

    // MARK: - Tag input

    func cancelTagInput() {
        tagInputText = ""
    }

    func commitTag(to item: ClipboardItem) {
        let normalized = TagNormalization.normalize(tagInputText)
        if !normalized.isEmpty { store.addTag(normalized, to: item) }
        cancelTagInput()
    }

    func suggestions(for item: ClipboardItem) -> [String] {
        TagSuggestions.suggestions(forInput: tagInputText, in: store.allTags, excluding: item.tags)
    }

    func formattedBytes(_ bytes: Int) -> String {
        // `ByteCountFormatStyle` is a Sendable, system-cached value type — no per-call allocation.
        bytes.formatted(.byteCount(style: .file, allowedUnits: [.bytes, .kb, .mb]))
    }
}
