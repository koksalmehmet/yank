// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import UIKit
import os
import UniformTypeIdentifiers

@MainActor
enum IOSPasteboardItemBuilder {
    static func text(
        _ text: String,
        marker: IOSPasteboardOriginMarker
    ) -> [[String: Any]] {
        [[
            UTType.utf8PlainText.identifier: text,
            marker.pasteboardType: marker.tokenData
        ]]
    }

    static func imagePNG(
        _ data: Data,
        marker: IOSPasteboardOriginMarker
    ) -> [[String: Any]] {
        [[
            UTType.png.identifier: data,
            marker.pasteboardType: marker.tokenData
        ]]
    }

    /// Recheck the write tag between generation reads so a concurrent external copy is never marked handled.
    static func writeAndValidateCurrentGeneration(
        _ items: [[String: Any]],
        marker: IOSPasteboardOriginMarker,
        setItems: ([[String: Any]]) -> Void,
        readChangeCount: () -> Int,
        readTypes: () -> [String],
        readData: (String) -> Data?
    ) -> Int? {
        setItems(items)
        let writtenGeneration = readChangeCount()
        guard marker.matches(
            pasteboardTypes: readTypes(),
            readData: readData
        ),
        readChangeCount() == writtenGeneration else {
            return nil
        }
        return writtenGeneration
    }
}

/// iOS clip edits (pin/bookmark/tag/OCR) and payload loading — built on the shared
/// `ClipboardMutations` so edits behave like macOS and stamp `modifiedAt` for sync.
/// Only the container app compiles this file; the keyboard and Share extension do not.
extension ClipStore {
    func togglePin(_ item: ClipboardItem) {
        mutate { ClipboardMutations.togglePin(&$0, id: item.id) }
    }

    func toggleBookmark(_ item: ClipboardItem) {
        mutate { ClipboardMutations.toggleBookmark(&$0, id: item.id) }
    }

    func addTag(_ tag: String, to item: ClipboardItem) {
        mutate { ClipboardMutations.addTag(tag, id: item.id, in: &$0) }
    }

    func removeTag(_ tag: String, from item: ClipboardItem) {
        mutate { ClipboardMutations.removeTag(tag, id: item.id, in: &$0) }
    }

    func setOCRText(_ text: String?, for item: ClipboardItem) {
        guard let text, ClipboardItem.isUsableOCRText(text) else { return }
        mutate { ClipboardMutations.setOCRText(text, id: item.id, in: &$0) }
    }

    var allTags: [String] {
        if let tagCache { return tagCache }
        let tags = ClipboardMutations.allTags(items)
        tagCache = tags
        return tags
    }

    /// Cache filtered results because the history view reads them repeatedly between edits.
    func filteredItems(search: String, activeTag: String?) -> [ClipboardItem] {
        filterCache.filtered(items, pending: pendingDeletion, search: search, activeTag: activeTag)
    }

    // MARK: - Batch edits (multi-select)

    func setPinned(_ pinned: Bool, for items: [ClipboardItem]) {
        let ids = Set(items.map(\.id))
        mutate { ClipboardMutations.setPinned(pinned, ids: ids, in: &$0) }
    }

    func setBookmarked(_ bookmarked: Bool, for items: [ClipboardItem]) {
        let ids = Set(items.map(\.id))
        mutate { ClipboardMutations.setBookmarked(bookmarked, ids: ids, in: &$0) }
    }

    struct ClipSharePreparation {
        let items: [Any]
        let skippedCount: Int
        let previewOnlyCount: Int

        var warningMessage: String? {
            var parts: [String] = []
            if skippedCount > 0 {
                parts.append(
                    skippedCount == 1
                        ? "1 clip could not be loaded and will be skipped."
                        : "\(skippedCount) clips could not be loaded and will be skipped."
                )
            }
            if previewOnlyCount > 0 {
                parts.append(
                    previewOnlyCount == 1
                        ? "1 clip was truncated and will share only its preview."
                        : "\(previewOnlyCount) clips were truncated and will share only their previews."
                )
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    enum ClipCopyResult: Equatable, Sendable {
        case copied
        case copiedPreviewOnly
        case payloadUnavailable
        case pasteboardFailed

        var succeeded: Bool {
            self == .copied || self == .copiedPreviewOnly
        }

        var bannerMessage: String {
            switch self {
            case .copied: "Copied"
            case .copiedPreviewOnly: "Copied preview only"
            case .payloadUnavailable: "Clip unavailable"
            case .pasteboardFailed: "Couldn't copy"
            }
        }

        var announcement: String {
            switch self {
            case .copied: "Copied to clipboard"
            case .copiedPreviewOnly: "Copied preview only to clipboard"
            case .payloadUnavailable: "Clip could not be loaded"
            case .pasteboardFailed: "Could not copy to clipboard"
            }
        }
    }

    func prepareShareItems(for items: [ClipboardItem]) async -> ClipSharePreparation {
        var payload: [Any] = []
        var skippedCount = 0
        var previewOnlyCount = 0
        let fileManager = FileManager.default

        for item in items {
            switch item.type {
            case .text:
                if item.isTruncated {
                    if let preview = item.textContent, !preview.isEmpty {
                        payload.append(preview)
                        previewOnlyCount += 1
                    } else {
                        skippedCount += 1
                    }
                } else if let text = await fullText(for: item) {
                    payload.append(text)
                } else {
                    skippedCount += 1
                }
            case .image:
                if let url = blobURL(for: item), fileManager.isReadableFile(atPath: url.path) {
                    payload.append(url)
                } else {
                    skippedCount += 1
                }
            }
        }
        return ClipSharePreparation(
            items: payload,
            skippedCount: skippedCount,
            previewOnlyCount: previewOnlyCount
        )
    }

    func fullText(for item: ClipboardItem) async -> String? {
        do {
            return try await ClipboardPayloadLoader.fullText(for: item, blobURL: blobURL(for: item))
        } catch {
            clipStoreLog.error("Failed to load full text for clip: \(error.localizedDescription)")
            return nil
        }
    }

    func imagePNGData(for item: ClipboardItem) async -> Data? {
        do {
            return try await ClipboardPayloadLoader.imagePNGData(for: item, blobURL: blobURL(for: item))
        } catch {
            clipStoreLog.error("Failed to load image data for clip: \(error.localizedDescription)")
            return nil
        }
    }

    nonisolated static func textChunk(
        for item: ClipboardItem,
        textURL: URL?,
        charCount: Int,
        byteOffset: Int = 0
    ) -> TextChunkPage? {
        TextChunkReader.page(
            for: item, textURL: textURL, charCount: charCount, byteOffset: byteOffset
        ) { error in
            clipStoreLog.error("Failed to read iOS text chunk: \(error.localizedDescription)")
        }
    }

    func itemSize(for item: ClipboardItem) -> Int? {
        if let inline = item.inlineSizeBytes { return inline }
        switch item.type {
        case .text:
            guard item.textFilename != nil, let url = blobURL(for: item) else {
                return item.textContent?.utf8.count
            }
            return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        case .image:
            guard let url = blobURL(for: item) else { return nil }
            return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        }
    }

    @discardableResult
    func copyToPasteboard(_ item: ClipboardItem) async -> ClipCopyResult {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return .pasteboardFailed }
        let generation = IOSAppLock.shared.lockGeneration
        guard let marker = pasteboardOriginMarkerForWrite(
            bundleIdentifier: Bundle.main.bundleIdentifier
        ) else {
            clipStoreLog.error("Cannot mark an iOS pasteboard write for this installation.")
            return .pasteboardFailed
        }

        let pasteboardItems: [[String: Any]]?
        switch item.type {
        case .text:
            if let text = await fullText(for: item) {
                pasteboardItems = IOSPasteboardItemBuilder.text(text, marker: marker)
            } else {
                pasteboardItems = nil
            }
        case .image:
            if let data = await imagePNGData(for: item) {
                pasteboardItems = IOSPasteboardItemBuilder.imagePNG(data, marker: marker)
            } else {
                pasteboardItems = nil
            }
        }
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked, IOSAppLock.shared.lockGeneration == generation else {
            return .pasteboardFailed
        }
        guard let pasteboardItems else { return .payloadUnavailable }
        guard writeOwnedPasteboardItems(pasteboardItems, marker: marker) else { return .pasteboardFailed }
        touch(item)
        return item.isTruncated ? .copiedPreviewOnly : .copied
    }

    @discardableResult
    func copyPlainTextToPasteboard(_ item: ClipboardItem) async -> ClipCopyResult {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else { return .pasteboardFailed }
        let generation = IOSAppLock.shared.lockGeneration
        guard item.type == .text, let text = await fullText(for: item), !text.isEmpty else {
            return .payloadUnavailable
        }
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked, IOSAppLock.shared.lockGeneration == generation else {
            return .pasteboardFailed
        }
        guard copyStringToPasteboard(text) else { return .pasteboardFailed }
        touch(item)
        return item.isTruncated ? .copiedPreviewOnly : .copied
    }

    @discardableResult
    func copyStringToPasteboard(_ text: String) -> Bool {
        guard let marker = pasteboardOriginMarkerForWrite(bundleIdentifier: Bundle.main.bundleIdentifier) else {
            clipStoreLog.error("Cannot mark an iOS pasteboard write for this installation.")
            return false
        }
        return writeOwnedPasteboardItems(IOSPasteboardItemBuilder.text(text, marker: marker), marker: marker)
    }

    func copySnippetToPasteboard(_ text: String) -> Bool {
        copyStringToPasteboard(text)
    }

    @discardableResult
    private func writeOwnedPasteboardItems(_ pasteboardItems: [[String: Any]], marker: IOSPasteboardOriginMarker) -> Bool {
        let pasteboard = UIPasteboard.general
        let writtenGeneration = IOSPasteboardItemBuilder.writeAndValidateCurrentGeneration(
            pasteboardItems,
            marker: marker,
            setItems: { pasteboard.setItems($0) },
            readChangeCount: { pasteboard.changeCount },
            readTypes: { pasteboard.types },
            readData: { pasteboard.data(forPasteboardType: $0) }
        )
        guard let writtenGeneration else { return false }
        IOSForegroundRefreshCoordinator.shared.markPasteboardChangeHandled(writtenGeneration)
        return true
    }
}
