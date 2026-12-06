// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct WaitingClipEntry: Identifiable {
    let clip: SyncWaitingClip
    let item: ClipboardItem

    var id: UUID { clip.id }
}

@MainActor
extension ClipboardStore {
    func markSyncStarted() {
        setSyncState(.syncing, failureKind: nil)
    }

    func markSyncSucceeded(at date: Date) {
        setSyncState(.healthy(lastSynced: date), failureKind: nil)
    }

    func markSyncFailed(_ message: String) {
        setSyncState(.failed(message: message), failureKind: nil)
    }

    func markSyncFailure(_ failure: SyncFailure) {
        setSyncState(.failed(message: failure.message), failureKind: failure.kind)
        // With no usable account no synced setting is coming to wait for.
        if failure.kind == .signedOut || failure.kind == .accountRestricted {
            isRetentionHeldForSettings = false
        }
    }

    func markClipsWaiting(_ clips: [SyncWaitingClip]) {
        guard clips != waitingClips else { return }
        waitingClips = clips
        NotificationCenter.default.post(name: .yankSyncStatusChanged, object: nil)
    }

    func markSyncProgress(clipsReceived: Int) {
        guard syncClipsReceived != clipsReceived || syncStatus != .syncing else { return }
        syncStatus = .syncing
        syncFailureKind = nil
        syncClipsReceived = clipsReceived
        NotificationCenter.default.post(name: .yankSyncStatusChanged, object: nil)
    }

    func clearSyncProgress() {
        guard syncClipsReceived != nil else { return }
        syncClipsReceived = nil
        NotificationCenter.default.post(name: .yankSyncStatusChanged, object: nil)
    }

    func markSyncedSettingsRead() {
        isRetentionHeldForSettings = false
    }

    func prepareForServerSync() {
        isRetentionHeldForSettings = true
        setLocalSyncState(reason: .disabled)
    }

    func discardAgedTombstones(among acknowledged: Set<UUID>) {
        guard !isHistoryLoadPending else { return }
        let kept = ClipboardRetention.prunedTombstones(tombstones, acknowledged: acknowledged, now: Date())
        guard kept.count != tombstones.count else { return }
        tombstones = kept
        persist(notify: false)
    }

    func markSyncUnavailable(reason: SyncStatus.Reason) {
        // No sync is running, so no synced setting is coming to wait for.
        isRetentionHeldForSettings = false
        setLocalSyncState(reason: reason)
        pruneExpired()
    }

    func markServerSyncOff() {
        resumeRetentionAfterLeavingServer()
        setLocalSyncState(reason: .disabled)
    }

    private func setLocalSyncState(reason: SyncStatus.Reason) {
        encryptionStatus = nil
        waitingClips = []
        setSyncState(.localOnly(reason: reason), failureKind: nil)
    }

    func restoreSyncState(_ status: SyncStatus, failureKind: SyncFailureKind?) {
        setSyncState(status, failureKind: failureKind)
    }

    private func setSyncState(_ status: SyncStatus, failureKind: SyncFailureKind?) {
        syncStatus = status
        syncFailureKind = failureKind
        syncClipsReceived = nil
        NotificationCenter.default.post(name: .yankSyncStatusChanged, object: nil)
    }

    /// The waiting clips that still exist and are not waiting out a delete, so a delete leaves the
    /// list at once and an undo brings the clip back.
    var visibleWaitingClips: [WaitingClipEntry] {
        guard !waitingClips.isEmpty else { return [] }
        let visible = PendingDeletePolicy.visibleItems(items, pending: pendingDeletion)
        let itemsByID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return waitingClips.compactMap { clip in
            itemsByID[clip.id].map { WaitingClipEntry(clip: clip, item: $0) }
        }
    }

    func markEncryptionStatus(_ status: SyncEncryptionStatus?) {
        encryptionStatus = status
    }

    var pendingDeletionIDs: Set<UUID> {
        Set(pendingDeletion?.items.map(\.id) ?? [])
    }

    func itemsForSync() -> [ClipboardItem] {
        items + SyncReconcile.tombstoneItems(tombstones)
    }

    private struct ReconcileOutcome {
        let changed: Bool
        let expiredVisibleCount: Int
    }

    /// Skip unchanged assignments so echoes of local pushes do not redraw the history or write to disk.
    private func applyReconciledInMemory(_ canonical: [ClipboardItem]) -> ReconcileOutcome {
        var result = SyncReconcile.apply(
            canonical: canonical,
            replacing: items,
            historyLimit: maxItems,
            retentionMinutes: isRetentionHeldForSettings ? 0 : captureSettings.retentionMinutes,
            now: Date()
        )
        let kept = retainingPendingUndo(result.visibleItems, from: SyncReconcile.split(canonical).visible)
        if kept.count != result.visibleItems.count {
            let previousIDs = Set(result.visibleItems.map(\.id))
            let restored = kept.filter { !previousIDs.contains($0.id) }
            let restoredIDs = Set(restored.map(\.id))
            let restoredReferences = Set(restored.flatMap { ClipboardBlobCleanup.references(in: $0) })
            let expiredRestored = restored.reduce(into: 0) { count, item in
                if result.tombstones[item.id] != nil { count += 1 }
            }
            result.visibleItems = kept
            result.tombstones = result.tombstones.filter { !restoredIDs.contains($0.key) }
            result.blobReferencesToDelete.removeAll { restoredReferences.contains($0) }
            result.expiredVisibleCount = max(0, result.expiredVisibleCount - expiredRestored)
            result.cappedVisibleCount = max(0, result.cappedVisibleCount - (restored.count - expiredRestored))
        }
        let changed = SyncReconcile.changesPersistedState(result, items: items, tombstones: tombstones)
        guard changed else { return ReconcileOutcome(changed: false, expiredVisibleCount: 0) }
        if result.cappedVisibleCount > 0 {
            Log.store.info(
                "Reconcile cap dropped \(result.cappedVisibleCount) clip(s); local limit is \(self.maxItems)."
            )
        }
        if result.expiredVisibleCount > 0 {
            Log.store.info("Reconcile retention expired \(result.expiredVisibleCount) synced clip(s).")
        }
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        items = result.visibleItems
        tombstones = result.tombstones
        return ReconcileOutcome(changed: true, expiredVisibleCount: result.expiredVisibleCount)
    }

    private func postReconciledChange() {
        NotificationCenter.default.post(name: .yankReconciledStoreDidChange, object: self)
    }

    func applyReconciled(_ canonical: [ClipboardItem]) {
        guard !isHistoryLoadPending else { return }
        let outcome = applyReconciledInMemory(canonical)
        if outcome.changed { persist(notify: outcome.expiredVisibleCount > 0) }
        if outcome.changed, outcome.expiredVisibleCount == 0 { postReconciledChange() }
    }

    func applyReconciledDurably(_ canonical: [ClipboardItem]) throws {
        guard !historyWritesDisabled, !isHistoryLoadPending else { throw PersistenceError.writesDisabled }
        let outcome = applyReconciledInMemory(canonical)
        persist(notify: outcome.expiredVisibleCount > 0)
        if outcome.changed, outcome.expiredVisibleCount == 0 { postReconciledChange() }
        try historyWriter.flush().get()
        releaseDeferredBlobDeletions(blobDeletionsAwaitingSnapshot)
    }

    func applyReconciledAwaitingDurability(_ canonical: [ClipboardItem]) async throws {
        guard !historyWritesDisabled, !isHistoryLoadPending else { throw PersistenceError.writesDisabled }
        let outcome = applyReconciledInMemory(canonical)
        let batch = blobDeletionsAwaitingSnapshot
        if outcome.changed, outcome.expiredVisibleCount == 0 { postReconciledChange() }
        try await historyWriter.awaitDurableSnapshot(
            stateChanged: outcome.changed,
            latestReceipt: latestHistoryWriteReceipt,
            schedule: {
                guard let receipt = persist(notify: outcome.expiredVisibleCount > 0) else {
                    throw PersistenceError.writesDisabled
                }
                return receipt
            }
        )
        releaseDeferredBlobDeletions(batch)
    }

    /// Deletes the batch's blob files that no current clip references, once the snapshot that
    /// stopped referencing them is durable, and forgets exactly that batch.
    func releaseDeferredBlobDeletions(_ batch: Set<ClipboardBlobReference>) {
        let referencedBlobs = Set(items.flatMap { ClipboardBlobCleanup.references(in: $0) })
        blobStore.deleteBlobReferences(Array(batch.subtracting(referencedBlobs)))
        blobDeletionsAwaitingSnapshot.subtract(batch)
    }

    func blobURL(for reference: SyncBlobReference) -> URL? {
        blobStore.blobURL(for: reference)
    }

    func writeBlob(_ data: Data, reference: SyncBlobReference) async throws {
        try await blobStore.writeSyncedBlob(data, reference: reference)
    }

    func deleteBlob(_ reference: SyncBlobReference) {
        blobStore.deleteSyncedBlob(reference)
    }
}
