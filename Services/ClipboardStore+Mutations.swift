// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

@MainActor
extension ClipboardStore {
    func delete(_ item: ClipboardItem) {
        softDelete([item])
    }

    func deleteItems(_ deleteItems: [ClipboardItem]) {
        softDelete(deleteItems)
    }

    private func softDelete(_ toDelete: [ClipboardItem]) {
        guard !toDelete.isEmpty else { return }
        let existing = pendingDeletion?.items ?? []
        let existingIDs = Set(existing.map(\.id))
        let additions = toDelete.filter { !existingIDs.contains($0.id) }
        guard !additions.isEmpty else { return }
        let expiringIDs = Set(additions.filter { $0.expiration != nil }.map(\.id))
        for clip in expiringClips where expiringIDs.contains(clip.item.id) {
            clip.pasteboardContents?.clearIfCurrent()
        }
        // At enqueue, not at commit: a copy made inside the undo window must not be dropped.
        if expiringIDs.count < additions.count { resetCaptureSuppression() }
        pendingDeletion = PendingDeletion(items: existing + additions)
        Feedback.emit(.delete)
    }

    @discardableResult
    func undoPendingDelete() -> Bool {
        guard let pending = pendingDeletion else { return false }
        let restored = pending.items.contains { item in
            if let expiration = item.expiration {
                return !expiration.hasExpired(at: .now) && expiringClips.contains { $0.item.id == item.id }
            }
            return items.contains { $0.id == item.id && !$0.isDeleted }
        }
        pendingDeletion = nil
        return restored
    }

    func retainingPendingUndo(_ kept: [ClipboardItem], from source: [ClipboardItem]) -> [ClipboardItem] {
        guard let pending = pendingDeletion else { return kept }
        let hidden = Set(pending.items.map(\.id))
        guard !hidden.isEmpty else { return kept }
        let keptIDs = Set(kept.map(\.id))
        let held = source.filter { hidden.contains($0.id) && !keptIDs.contains($0.id) && !$0.isDeleted }
        guard !held.isEmpty else { return kept }
        return (kept + held).sorted { $0.timestamp > $1.timestamp }
    }

    func commitPendingDeleteIfNeeded() {
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        let ids = Set(pending.items.map(\.id))
        discardExpiringClips(among: ids)
        guard pending.items.contains(where: { $0.expiration == nil }) else { return }
        let result = ClipboardMutations.removeItems(ids: ids, from: items)
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        recordTombstones(result.tombstones)
        items = result.items
        persist()
    }

    func togglePin(for item: ClipboardItem) {
        ClipboardMutations.togglePin(&items, id: item.id)
        persist()
        Feedback.emit(.pin)
    }

    /// Swaps in clips that a Saved migration released from their pin, bookmark and tags.
    func replaceItems(_ replacements: [ClipboardItem]) {
        guard !replacements.isEmpty else { return }
        let byID = Dictionary(replacements.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        items = items.map { byID[$0.id] ?? $0 }
        persist()
    }

    func toggleBookmark(for item: ClipboardItem) {
        ClipboardMutations.toggleBookmark(&items, id: item.id)
        persist()
    }

    var allTags: [String] { cachedTags }

    /// Search / `#tag` / `@app`-filtered, pinned-first. Memoised until `items` changes,
    /// since callers re-read this on every render.
    func filteredItems(search: String, activeTag: String?) -> [ClipboardItem] {
        filterCache.filtered(items, pending: pendingDeletion, search: search, activeTag: activeTag)
    }

    func addTag(_ tag: String, to item: ClipboardItem) {
        ClipboardMutations.addTag(tag, id: item.id, in: &items)
        persist()
    }

    func removeTag(_ tag: String, from item: ClipboardItem) {
        ClipboardMutations.removeTag(tag, id: item.id, in: &items)
        persist()
    }

    func setOCRText(_ text: String?, for item: ClipboardItem) {
        guard let text, ClipboardItem.isUsableOCRText(text) else { return }
        ClipboardMutations.setOCRText(text, id: item.id, in: &items)
        persist()
    }

    func setAIEnrichment(tags: [String], title: String?, for item: ClipboardItem) {
        ClipboardMutations.setAIEnrichment(tags: tags, title: title, id: item.id, in: &items)
        persist()
    }

    func moveToTop(_ item: ClipboardItem) {
        if ClipboardMutations.moveToTop(item.id, in: &items) { persist() }
    }

    func moveToTop(_ selectedItems: [ClipboardItem]) {
        let ids = selectedItems.map(\.id)
        if ClipboardMutations.moveToTop(ids, in: &items) { persist() }
    }

    func clear() {
        discardExpiringClips(among: Set(expiringClips.map(\.item.id)))
        pendingDeletion = nil
        resetCaptureSuppression()
        heldElements = []
        let result = ClipboardMutations.removeItems(ids: Set(items.map(\.id)), from: items)
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        recordTombstones(result.tombstones)
        items = result.items
        persist()
    }

    func editText(_ text: String, in original: ClipboardItem) async -> Bool {
        guard original.type == .text, !text.allSatisfy(\.isWhitespace), !historyWritesDisabled else { return false }
        let storage = await Task.detached(priority: .userInitiated) { TextCapturePlan.make(for: text).storage }.value
        guard !Task.isCancelled else { return false }
        let content: String
        var blob: PersistedClipboardCaptureBlobs?
        var size: Int?
        var searchIndex: String?
        switch storage {
        case let .inline(text):
            content = text
        case let .fileBacked(preview, fullText, originalSize, index):
            guard let written = await blobStore.persistCaptureBlobs(primary: .text(fullText), richArchive: nil) else {
                return false
            }
            content = preview
            blob = written
            size = originalSize
            searchIndex = index
        case .truncated:
            return false
        }
        guard !Task.isCancelled, !isHistoryLoadPending, !historyWritesDisabled,
              let index = items.firstIndex(of: original),
              pendingDeletion?.items.contains(where: { $0.id == original.id }) != true else {
            if let blob { await blobStore.discardCaptureBlobs(blob) }
            return false
        }
        let replacement = ClipboardItem(
            id: original.id, type: .text, timestamp: original.timestamp, sourceApp: original.sourceApp,
            textContent: content, textFilename: blob?.primaryFilename, isPinned: original.isPinned,
            isBookmarked: original.isBookmarked, tags: original.tags, originalSizeBytes: size, searchIndex: searchIndex,
            modifiedAt: max(.now, original.modifiedAt.addingTimeInterval(0.001)), deviceOrigin: original.deviceOrigin,
            annotationClocks: original.annotationClocks ?? .init(allAt: original.modifiedAt),
            deviceName: original.deviceName
        )
        items[index] = replacement
        blobDeletionsAwaitingSnapshot.formUnion(ClipboardBlobCleanup.referencesToDelete(removing: [original], keeping: items))
        resetCaptureSuppression()
        return persist() != nil
    }
}
