// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import Observation
import os
#if canImport(WidgetKit)
import WidgetKit
#endif

let clipStoreLog = Logger(subsystem: "com.thepatientzero.yank", category: "store")

/// iOS clipboard store. Captures the clipboard while the host app is foreground or via explicit
/// extension handoff — no background clipboard monitoring on iOS. Only the container app compiles
/// this type and keeps canonical history in the shared App Group. The keyboard reads a bounded
/// projection, not this store, and the Share extension writes a separate handoff inbox.
@MainActor
@Observable
final class ClipStore: SyncableStore, SyncEncryptionStatusReporting, SyncIssueReporting, PendingDeletionReporting,
    ClipSourceSyncStore {
    private struct PendingForegroundCapture {
        let pasteboardGeneration: Int
        let item: ClipboardItem
        let deferredBlobDeletions: Set<ClipboardBlobReference>
    }

    private enum PersistenceError: LocalizedError {
        case appGroupUnavailable
        case writesDisabled
        case invalidShareCapture
        case blobWriteFailed

        var errorDescription: String? {
            switch self {
            case .appGroupUnavailable:
                "The shared App Group container is unavailable."
            case .writesDisabled:
                "History writes are disabled because the saved snapshot could not be loaded."
            case .invalidShareCapture:
                "A pending shared item is invalid."
            case .blobWriteFailed:
                "A shared clip payload could not be saved."
            }
        }
    }

    private(set) var items: [ClipboardItem] = [] {
        didSet {
            filterCache.invalidate()
            tagCache = nil
            contentRevision &+= 1
        }
    }

    /// History elements this build cannot read (for example written by another version). They
    /// are written back unchanged on every save and their files are never deleted. Observed so
    /// the history screen can tell the user.
    private(set) var heldElements: [HeldHistoryElement] = [] {
        didSet { blobStore.protectedFilenames = Set(heldElements.flatMap(\.filenames)) }
    }

    var heldClipCount: Int { heldElements.count }

    private(set) var contentRevision: UInt64 = 0

    private(set) var firstSyncState: FirstSyncState = .idle

    /// Wait for history to load before showing an empty state or onboarding.
    private(set) var hasLoaded = false

    private(set) var syncStatus: SyncStatus = .localOnly(reason: .notProvisioned) {
        didSet { isSyncOff = ClipboardRetention.isSyncOff(syncStatus) }
    }

    /// Whether sync has reported that it is off. False until it does, however the status starts,
    /// so a launch with sync on never ages out a delete that has not been pushed yet.
    @ObservationIgnored private var isSyncOff = false

    /// Clip records iCloud has delivered so far in a pull that spans several pages; nil otherwise.
    private(set) var syncClipsReceived: Int?

    private(set) var syncFailureKind: SyncFailureKind?

    private(set) var waitingClips: [SyncWaitingClip] = []

    struct WaitingClip: Identifiable {
        let clip: SyncWaitingClip
        let item: ClipboardItem

        var id: UUID { clip.id }
    }

    var visibleWaitingClips: [WaitingClip] {
        guard !waitingClips.isEmpty else { return [] }
        let visible = PendingDeletePolicy.visibleItems(items, pending: pendingDeletion)
        let itemsByID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return waitingClips.compactMap { clip in
            itemsByID[clip.id].map { WaitingClip(clip: clip, item: $0) }
        }
    }

    private(set) var encryptionStatus: SyncEncryptionStatus?

    /// Surface blob setup failures because content may be missing or lack the intended data protection class.
    private(set) var storageUnavailable = false

    /// Block writes and sync while protected files await the first device unlock.
    private(set) var isAwaitingFirstUnlock = false

    @ObservationIgnored private var tombstones: [UUID: Date] = [:]
    /// Retain unreferenced blobs until a durable snapshot omits them. Failed writes leave them queued.
    @ObservationIgnored private var blobDeletionsAwaitingSnapshot: Set<ClipboardBlobReference> = []

    private(set) var pendingDeletion: PendingDeletion? {
        didSet { filterCache.invalidate() }
    }
    @ObservationIgnored private var pendingDeletionCommitTask: Task<Void, Never>?

    /// Memoised filtered/sorted view of `items`, invalidated when `items` changes. Internal
    /// (not private) so `filteredItems` in `ClipStore+Mutations` can read it. Only the container
    /// app compiles this file.
    @ObservationIgnored var filterCache = ClipFilterCache()
    @ObservationIgnored var tagCache: [String]?

    private enum StorageFault {
        case missingContainer
        case folderSetup
        case unreadableHistory
        /// The history is corrupt or its recovery failed: fail closed, never retried.
        case unusableHistory
        case keyboardProjection
    }

    @ObservationIgnored private var storageFaults: Set<StorageFault> = []
    @ObservationIgnored private var historyWritesDisabled = false
    /// Prevent writes and sync until hydration so an empty in-memory list cannot replace the saved file.
    @ObservationIgnored private var isHistoryLoadPending = false
    @ObservationIgnored private var hydrateTask: Task<Void, Never>?
    @ObservationIgnored private var retentionPassOwed = false
    @ObservationIgnored private let appGroupContext: AppGroupContext?
    @ObservationIgnored private let backupExclusion: BackupExclusion?
    @ObservationIgnored private var isDrainingShareInbox = false
    @ObservationIgnored private var pendingForegroundCapture: PendingForegroundCapture?
    @ObservationIgnored private var latestHistoryWriteReceipt: HistorySnapshotWriteReceipt?

    /// Shared snapshot → encode → write pipeline (same type as the macOS store). Writes
    /// immediately (debounce `.zero`) rather than batching. Only the container app compiles this
    /// file; the keyboard and Share extension do not.
    @ObservationIgnored private lazy var historyWriter: HistorySnapshotWriter? = {
        guard let appGroupContext else { return nil }
        return HistorySnapshotWriter(
            historyURL: appGroupContext.historyURL,
            tombstonesURL: appGroupContext.tombstonesURL,
            writeOptions: Self.historyWriteOptions,
            queueLabel: "com.thepatientzero.yank.ios.save"
        )
    }()

    nonisolated static let appGroup = AppGroupContext.identifier
    /// Persist a missing-history marker until sync can clear the iCloud download position.
    nonisolated static let pullPositionRestartPendingKey = "yank.pullPositionRestartPending"
    nonisolated private static let historyWriteOptions: Data.WritingOptions = [
        .atomic,
        .completeFileProtectionUntilFirstUserAuthentication
    ]

    private var historyURL: URL? { appGroupContext?.historyURL }
    private var tombstonesURL: URL? { appGroupContext?.tombstonesURL }
    private var sourceFile: ClipSourceFile? {
        appGroupContext.map {
            ClipSourceFile(directory: $0.containerURL.appendingPathComponent("ClipSources", isDirectory: true))
        }
    }
    @ObservationIgnored private let sourceIO = DispatchQueue(label: "com.thepatientzero.yank.ios.sources", qos: .utility)
    @ObservationIgnored private var storedSources: ClipSourceStore?
    @ObservationIgnored private var sourceRevision = 0
    @ObservationIgnored private var durableSourceRevision = 0

    private var canSyncSources: Bool {
        hasLoaded && !isAwaitingFirstUnlock && !historyWritesDisabled
    }

    var sourcesForSync: ClipSourceStore? {
        canSyncSources ? storedSources : nil
    }

    func prepareSourcesForCloudSync() async throws {
        guard canSyncSources, let sourceFile else { return }
        if storedSources == nil {
            let loaded: ClipSourceStore = try await withCheckedThrowingContinuation { continuation in
                sourceIO.async { continuation.resume(with: Result { try sourceFile.loadDurably() }) }
            }
            try Task.checkCancellation()
            guard canSyncSources else { return }
            if storedSources == nil { storedSources = loaded }
        }
        pruneSources()
        try await flushSources()
    }

    func replaceSourcesForSync(_ sources: ClipSourceStore) throws {
        guard sourcesForSync != nil, let sourceFile else { throw PersistenceError.writesDisabled }
        try sourceIO.sync { try sourceFile.saveDurably(sources) }
        storedSources = sources
        sourceRevision += 1
        durableSourceRevision = sourceRevision
    }

    func replaceSourcesFromCloudSync(_ sources: ClipSourceStore) async throws {
        try Task.checkCancellation()
        guard sourcesForSync != nil else { throw PersistenceError.writesDisabled }
        storedSources = sources
        sourceRevision += 1
        try await flushSources()
    }

    private func flushSources() async throws {
        guard sourceRevision > durableSourceRevision, let sources = sourcesForSync, let sourceFile else { return }
        let revision = sourceRevision
        try await withCheckedThrowingContinuation { continuation in
            sourceIO.async { continuation.resume(with: Result { try sourceFile.saveDurably(sources) }) }
        }
        durableSourceRevision = max(durableSourceRevision, revision)
    }

    @discardableResult
    private func pruneSources() -> Bool {
        guard var sources = sourcesForSync, !sources.isEmpty,
              sources.keepOnly(Set(items.map(\.id))) else { return false }
        storedSources = sources
        sourceRevision += 1
        return true
    }

    private var blobStore: IOSClipBlobStore

    /// Zero means no age expiry.
    private var prefs: UserDefaults? { appGroupContext?.defaults }
    /// The most unsaved clips the history holds. Tests lower it to reach the cap.
    var clipCeiling = KeepFor.clipCeiling
    private var retentionMinutes: Int {
        prefs.map { KeepFor.migrated(fromMinutes: SettingsDefaults.storedRetentionMinutes(in: $0)).minutes } ?? 0
    }
    private var syncRoute: SyncRoute { IOSSettings.storedSyncRoute(in: prefs) }

    /// Wait for synced settings before expiring clips because a stale local window could delete them on every device.
    private var hasReadSyncedSettings = false
    private var effectiveRetentionMinutes: Int {
        syncRoute != .off && !hasReadSyncedSettings ? 0 : retentionMinutes
    }

    /// Refresh the keyboard projection when the retention window changes even if it removes no clips.
    @ObservationIgnored private var projectedRetentionMinutes = 0

    /// Call and await `hydrate()` before using a store opened with deferred loading.
    init(context: AppGroupContext? = AppGroupContext.live(), deferHistoryLoad: Bool = false) {
        self.appGroupContext = context
        self.backupExclusion = context.map(BackupExclusion.init(context:))
        self.blobStore = IOSClipBlobStore(directory: context?.blobsURL)
        guard let context else {
            storageFaults.insert(.missingContainer)
            refreshStorageState()
            hasLoaded = true
            clipStoreLog.error("App Group container is unavailable; iOS storage is disabled.")
            return
        }
        prepareStorage(context: context, deferHistoryLoad: deferHistoryLoad)
        if !isHistoryLoadPending {
            finishStorageSetup()
        }
    }

    private func prepareStorage(context: AppGroupContext, deferHistoryLoad: Bool) {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: context.blobsURL, withIntermediateDirectories: true)
        } catch {
            storageFaults.insert(.folderSetup)
            clipStoreLog.error("Failed to create iOS blobs directory: \(error.localizedDescription)")
        }
        // Set the protection class explicitly so blobs stay encrypted and background reads work after first unlock.
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: context.blobsURL.path
            )
        } catch {
            storageFaults.insert(.folderSetup)
            clipStoreLog.error("Failed to set iOS blobs data-protection class: \(error.localizedDescription)")
        }
        protectExistingHistoryFiles()
        // A retry clears the faults it owns first, so writes the load needs are not still disabled.
        refreshStorageState()
        if deferHistoryLoad {
            isHistoryLoadPending = true
            return
        }
        let historyFileExisted = historyFileExistsOrIsPending()
        applyLoadResult(
            HistorySnapshotLoader.load(historyURL: context.historyURL, tombstonesURL: context.tombstonesURL),
            historyFileExisted: historyFileExisted
        )
    }

    /// Concurrent and repeated callers share one load.
    func hydrate() async {
        if let hydrateTask {
            await hydrateTask.value
            return
        }
        guard isHistoryLoadPending else { return }
        guard let historyURL, let tombstonesURL else {
            isHistoryLoadPending = false
            hasLoaded = true
            return
        }
        let task = Task { @MainActor in
            // Check file readability before the loader can replay an interrupted write.
            let historyFileExisted = self.historyFileExistsOrIsPending()
            let result = await Task.detached(priority: .userInitiated) {
                HistorySnapshotLoader.load(historyURL: historyURL, tombstonesURL: tombstonesURL)
            }.value
            // Clear this first: the load guard would drop the writes the next two calls make.
            self.isHistoryLoadPending = false
            self.applyLoadResult(result, historyFileExisted: historyFileExisted)
            self.finishStorageSetup()
        }
        hydrateTask = task
        await task.value
    }

    /// Sweep orphans only after a successful load. An empty failed load makes every blob look orphaned.
    private func finishStorageSetup() {
        reconcileBackupExclusionInBackground()
        if !historyWritesDisabled {
            sweepOrphanBlobs()
            publishKeyboardProjection()
            publishPinnedWidgetProjection()
        }
        hasLoaded = true
        if retentionPassOwed {
            retentionPassOwed = false
            enforceRetentionAndLimit()
        }
    }

    private func refreshStorageState() {
        let unavailable = !storageFaults.isEmpty
        if storageUnavailable != unavailable { storageUnavailable = unavailable }
        let awaitingUnlock = storageFaults.contains(.unreadableHistory)
            && storageFaults.isSubset(of: [.unreadableHistory, .folderSetup])
        if isAwaitingFirstUnlock != awaitingUnlock { isAwaitingFirstUnlock = awaitingUnlock }
        historyWritesDisabled = !storageFaults.isDisjoint(
            with: [.missingContainer, .unreadableHistory, .unusableHistory]
        )
    }

    /// Retry faults caused by storage awaiting device unlock. Clear a projection fault only after a successful projection write.
    @discardableResult
    func retryStorageIfUnreadable() -> Bool {
        guard isAwaitingFirstUnlock, let appGroupContext else { return false }
        storageFaults.subtract([.folderSetup, .unreadableHistory, .keyboardProjection])
        prepareStorage(context: appGroupContext, deferHistoryLoad: false)
        guard !historyWritesDisabled else { return false }
        finishStorageSetup()
        enforceRetentionAndLimit()
        clipStoreLog.notice("Protected storage became readable; history re-read")
        return true
    }

    /// The same generation can retry a failed write without creating another clip or blob.
    @discardableResult
    func captureForegroundText(
        _ text: String,
        pasteboardGeneration: Int,
        hasRichContent: Bool,
        sourceApp: String? = nil
    ) async -> IOSForegroundCaptureOutcome {
        await captureText(
            text,
            sourceApp: sourceApp,
            pasteboardGeneration: pasteboardGeneration,
            hasRichContent: hasRichContent
        )
    }

    private func captureText(
        _ text: String,
        sourceApp: String?,
        pasteboardGeneration: Int,
        hasRichContent: Bool
    ) async -> IOSForegroundCaptureOutcome {
        await hydrate()
        guard !historyWritesDisabled else { return .retryableFailure }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .terminalPolicyRejection
        }

        if let outcome = await retryPendingForegroundCapture(pasteboardGeneration: pasteboardGeneration) {
            return outcome
        }

        let plan = TextCapturePlan.make(for: text)

        var item: ClipboardItem
        switch plan.storage {
        case .inline(let content):
            item = ClipboardItem.text(content, sourceApp: sourceApp)
        case .fileBacked(let preview, let fullText, let originalSizeBytes, let searchIndex):
            guard let filename = await saveTextBlob(fullText) else {
                return .retryableFailure
            }
            item = ClipboardItem.largeText(
                preview: preview, filename: filename, sourceApp: sourceApp,
                originalSizeBytes: originalSizeBytes, searchIndex: searchIndex
            )
        case .truncated(let preview, let originalSizeBytes):
            item = ClipboardItem.truncatedText(
                preview: preview, originalSizeBytes: originalSizeBytes, sourceApp: sourceApp
            )
        }
        item.hasRichContent = hasRichContent
        item.deviceOrigin = DeviceIdentity.current
        if case .inline = plan.storage,
           let refreshedID = refreshDuplicateCapture(with: item) {
            prepareForegroundCapture(
                itemID: refreshedID,
                pasteboardGeneration: pasteboardGeneration,
                deferredBlobDeletions: []
            )
            let receipt = persist(notify: false)
            return await finishForegroundCapture(
                itemID: refreshedID,
                pasteboardGeneration: pasteboardGeneration,
                receipt: receipt
            )
        }
        return await insertForegroundCapture(item, pasteboardGeneration: pasteboardGeneration)
    }

    /// Image captures share the text capture durability contract, but each image remains a separate clip.
    @discardableResult
    func captureForegroundImage(
        _ pngData: Data,
        pasteboardGeneration: Int
    ) async -> IOSForegroundCaptureOutcome {
        await hydrate()
        guard !historyWritesDisabled else { return .retryableFailure }
        if let outcome = await retryPendingForegroundCapture(pasteboardGeneration: pasteboardGeneration) {
            return outcome
        }
        guard let filename = await saveImageBlob(pngData) else { return .retryableFailure }
        var item = ClipboardItem.image(filename: filename)
        item.deviceOrigin = DeviceIdentity.current
        return await insertForegroundCapture(item, pasteboardGeneration: pasteboardGeneration)
    }

    /// Retry a failed capture before reading the pasteboard to avoid another permission prompt.
    func retryPendingForegroundCapture(
        pasteboardGeneration: Int
    ) async -> IOSForegroundCaptureOutcome? {
        guard let pending = pendingForegroundCapture,
              pending.pasteboardGeneration == pasteboardGeneration,
              let current = items.first(where: { $0.id == pending.item.id }),
              isSameForegroundCaptureVersion(current, pending.item) else { return nil }
        let receipt = persist(notify: false)
        return await finishForegroundCapture(
            itemID: pending.item.id,
            pasteboardGeneration: pasteboardGeneration,
            receipt: receipt
        )
    }

    private func insertForegroundCapture(
        _ item: ClipboardItem,
        pasteboardGeneration: Int
    ) async -> IOSForegroundCaptureOutcome {
        items.insert(item, at: 0)
        let deferredBlobDeletions = applyHistoryLimit(deferBlobDeletion: true)
        prepareForegroundCapture(
            itemID: item.id,
            pasteboardGeneration: pasteboardGeneration,
            deferredBlobDeletions: deferredBlobDeletions
        )
        let receipt = persist(notify: false)
        return await finishForegroundCapture(
            itemID: item.id,
            pasteboardGeneration: pasteboardGeneration,
            receipt: receipt
        )
    }

    private func prepareForegroundCapture(
        itemID: UUID,
        pasteboardGeneration: Int,
        deferredBlobDeletions: [ClipboardBlobReference]
    ) {
        let carriedDeletions = pendingForegroundCapture?.deferredBlobDeletions ?? []
        let item = items.first { $0.id == itemID }
        guard let item else { return }
        pendingForegroundCapture = PendingForegroundCapture(
            pasteboardGeneration: pasteboardGeneration,
            item: item,
            deferredBlobDeletions: carriedDeletions.union(deferredBlobDeletions)
        )
    }

    /// Compare only fields owned by capture. User and derived annotations may legitimately
    /// change while a failed checkpoint is pending, but a remote replacement of the record's
    /// payload must not be mistaken for the original pasteboard capture.
    private func isSameForegroundCaptureVersion(
        _ current: ClipboardItem,
        _ pending: ClipboardItem
    ) -> Bool {
        current.id == pending.id
            && current.type == pending.type
            && current.timestamp == pending.timestamp
            && current.sourceApp == pending.sourceApp
            && current.textContent == pending.textContent
            && current.textFilename == pending.textFilename
            && current.imageFilename == pending.imageFilename
            && current.richFilename == pending.richFilename
            && current.hasRichContent == pending.hasRichContent
            && current.isTruncated == pending.isTruncated
            && current.originalSizeBytes == pending.originalSizeBytes
            && current.searchIndex == pending.searchIndex
            && current.modifiedAt == pending.modifiedAt
            && current.deletedAt == pending.deletedAt
            && current.deviceOrigin == pending.deviceOrigin
    }

    private func finishForegroundCapture(
        itemID: UUID,
        pasteboardGeneration: Int,
        receipt: HistorySnapshotWriteReceipt?
    ) async -> IOSForegroundCaptureOutcome {
        guard let receipt else { return .retryableFailure }
        switch await receipt.value() {
        case .success:
            if pendingForegroundCapture?.pasteboardGeneration == pasteboardGeneration,
               pendingForegroundCapture?.item.id == itemID {
                releaseDeferredBlobDeletions(pendingForegroundCapture?.deferredBlobDeletions ?? [])
                pendingForegroundCapture = nil
            }
            NotificationCenter.default.post(name: .yankLocalStoreDidChange, object: self)
            return .durable
        case .failure(let error):
            clipStoreLog.error(
                "Failed to durably save foreground pasteboard capture: \(error.localizedDescription)"
            )
            return .retryableFailure
        }
    }

    private func saveTextBlob(_ text: String, filename: String? = nil) async -> String? {
        await blobStore.saveText(text, filename: filename)
    }

    private func saveImageBlob(_ data: Data, filename: String? = nil) async -> String? {
        await blobStore.saveImage(data, filename: filename)
    }

    /// Import file-per-capture extension handoffs into canonical history. Each entry is
    /// removed only after the canonical snapshot is durably committed; stable entry IDs
    /// make a retry after interruption idempotent.
    @discardableResult
    func drainShareInbox() async -> Set<String> {
        var successfulSources: Set<String> = []
        await hydrate()
        guard !storageUnavailable,
              !historyWritesDisabled,
              !isDrainingShareInbox,
              let inbox = appGroupContext?.shareInbox else { return successfulSources }
        isDrainingShareInbox = true
        defer { isDrainingShareInbox = false }
        do {
            try await Task.detached(priority: .utility) {
                try inbox.sweepKeyboardPreviews()
            }.value
        } catch {
            clipStoreLog.error("Failed to clear stale shared-text previews: \(error.localizedDescription)")
        }
        do {
            let entries = try await Task.detached(priority: .utility) {
                try inbox.recoverablePendingEntries()
            }.value
            for entry in entries {
                do {
                    var didImport = false
                    // The receipt survives deduplication and deletion because neither leaves a clip with the entry ID.
                    let entryID = entry.id
                    let alreadyProcessed = try await Task.detached(priority: .utility) {
                        try inbox.isProcessed(entryID)
                    }.value
                    if !alreadyProcessed, !items.contains(where: { $0.id == entry.id }) {
                        try await importShareCapture(entry, from: inbox)
                        didImport = true
                    }
                    // An entry ID in memory is insufficient. Checkpoint the current history before removing the handoff.
                    persist(notify: didImport)
                    try await flushPendingWritesBeforeSuspension()
                    if !alreadyProcessed {
                        try await Task.detached(priority: .utility) {
                            try inbox.markProcessed(entryID)
                        }.value
                    }
                    try await Task.detached(priority: .utility) {
                        try inbox.remove(entry)
                    }.value
                    if let source = entry.sourceApp {
                        successfulSources.insert(source)
                    }
                } catch {
                    guard isUnrecoverableSharePayloadError(error) else { throw error }
                    try await Task.detached(priority: .utility) {
                        try inbox.remove(entry)
                    }.value
                    clipStoreLog.error("Discarded an invalid shared image payload.")
                }
            }
        } catch {
            clipStoreLog.error("Failed to import shared capture: \(error.localizedDescription)")
        }
        return successfulSources
    }

    private func isUnrecoverableSharePayloadError(_ error: any Error) -> Bool {
        guard let inboxError = error as? ShareCaptureInbox.Error else { return false }
        switch inboxError {
        case .invalidEntry, .missingPayload, .payloadTooLarge:
            return true
        case .quotaExceeded, .textTooLarge, .unsupportedVersion:
            return false
        }
    }

    private func importShareCapture(
        _ entry: ShareCaptureInbox.Entry,
        from inbox: ShareCaptureInbox
    ) async throws {
        switch entry.kind {
        case .text:
            try await importTextShareCapture(entry)
        case .image:
            try await importImageShareCapture(entry, from: inbox)
        }
    }

    private func importTextShareCapture(_ entry: ShareCaptureInbox.Entry) async throws {
        guard let text = entry.text else { throw PersistenceError.invalidShareCapture }
        let plan = TextCapturePlan.make(for: text)
        var item = try await importedTextItem(for: entry, storage: plan.storage)
        item.deviceOrigin = DeviceIdentity.current
        if refreshDuplicateCapture(with: item) != nil { return }
        insertImported(item)
    }

    private func importedTextItem(
        for entry: ShareCaptureInbox.Entry,
        storage: TextCapturePlan.Storage
    ) async throws -> ClipboardItem {
        switch storage {
        case .inline(let content):
            return ClipboardItem(
                id: entry.id, type: .text, timestamp: entry.createdAt,
                sourceApp: entry.sourceApp, textContent: content, modifiedAt: entry.createdAt
            )
        case .fileBacked(let preview, let fullText, let originalSizeBytes, let searchIndex):
            let filename = entry.id.uuidString + "." + SyncBlobKind.text.allowedExtension
            guard await saveTextBlob(fullText, filename: filename) != nil else {
                throw PersistenceError.blobWriteFailed
            }
            return ClipboardItem(
                id: entry.id, type: .text, timestamp: entry.createdAt,
                sourceApp: entry.sourceApp, textContent: preview, textFilename: filename,
                originalSizeBytes: originalSizeBytes, searchIndex: searchIndex,
                modifiedAt: entry.createdAt
            )
        case .truncated(let preview, let originalSizeBytes):
            return ClipboardItem(
                id: entry.id, type: .text, timestamp: entry.createdAt,
                sourceApp: entry.sourceApp, textContent: preview, isTruncated: true,
                originalSizeBytes: originalSizeBytes, modifiedAt: entry.createdAt
            )
        }
    }

    private func importImageShareCapture(
        _ entry: ShareCaptureInbox.Entry,
        from inbox: ShareCaptureInbox
    ) async throws {
        let data = try await Task.detached(priority: .userInitiated) {
            try inbox.imagePayload(for: entry)
        }.value
        let filename = entry.id.uuidString + "." + SyncBlobKind.image.allowedExtension
        guard await saveImageBlob(data, filename: filename) != nil else {
            throw PersistenceError.blobWriteFailed
        }
        insertImported(
            ClipboardItem(
                id: entry.id, type: .image, timestamp: entry.createdAt,
                sourceApp: entry.sourceApp, imageFilename: filename,
                modifiedAt: entry.createdAt
            )
        )
    }

    private func insertImported(_ importedItem: ClipboardItem) {
        var item = importedItem
        item.deviceOrigin = DeviceIdentity.current
        items.insert(item, at: 0)
        applyHistoryLimit()
    }

    /// Deduplicate inline text only on local capture. Sync identifies records by UUID.
    private func refreshDuplicateCapture(with incoming: ClipboardItem) -> UUID? {
        // A clip waiting out its undo window is not a match: the fresh copy must outlive it.
        guard case .refresh(let existingID) = DuplicateCaptureDecision.decide(
            for: incoming,
            in: items,
            pending: pendingDeletion
        ),
              ClipboardMutations.refreshDuplicateCapture(
                  existingID: existingID,
                  with: incoming,
                  in: &items
              ) else { return nil }
        return existingID
    }

    func touch(_ item: ClipboardItem) {
        moveToTop(item.id)
    }

    private func moveToTop(_ id: UUID) {
        guard ClipboardMutations.moveToTop(id, in: &items) else { return }
        persist()
    }

    func delete(_ item: ClipboardItem) {
        softDelete([item])
    }

    func delete(_ items: [ClipboardItem]) {
        guard !items.isEmpty else { return }
        softDelete(items)
    }

    private func softDelete(_ toDelete: [ClipboardItem]) {
        commitPendingDelete()
        let deletion = PendingDeletion(items: toDelete)
        pendingDeletion = deletion
        armPendingDeletionCommitTimer(for: deletion.id)
    }

    func undoPendingDelete() {
        pendingDeletionCommitTask?.cancel()
        pendingDeletionCommitTask = nil
        pendingDeletion = nil
    }

    func commitPendingDelete() {
        pendingDeletionCommitTask?.cancel()
        pendingDeletionCommitTask = nil
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        removeItems(ids: Set(pending.items.map(\.id)))
    }

    private func armPendingDeletionCommitTimer(for deletionID: UUID) {
        pendingDeletionCommitTask?.cancel()
        pendingDeletionCommitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(PendingDeletePolicy.undoWindowSeconds))
            guard !Task.isCancelled, let self, self.pendingDeletion?.id == deletionID else { return }
            self.commitPendingDelete()
        }
    }

    private func removeItems(ids: Set<UUID>) {
        let result = ClipboardMutations.removeItems(ids: ids, from: items)
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        recordTombstones(result.tombstones)
        items = result.items
        persist()
    }

    private func recordTombstones(_ newTombstones: [UUID: Date]) {
        for (id, date) in newTombstones {
            tombstones[id] = date
        }
    }

    func mutate(_ block: (inout [ClipboardItem]) -> Void) {
        block(&items)
        persist()
    }

    struct ClipTextPayloadRevision: Equatable, Sendable {
        let id: UUID
        let type: ClipboardItemType
        let textContent: String?
        let textFilename: String?
        let richFilename: String?
        let hasRichContent: Bool
        let isTruncated: Bool
        let originalSizeBytes: Int?
        let searchIndex: String?

        init(_ item: ClipboardItem) {
            self.id = item.id
            self.type = item.type
            self.textContent = item.textContent
            self.textFilename = item.textFilename
            self.richFilename = item.richFilename
            self.hasRichContent = item.hasRichContent
            self.isTruncated = item.isTruncated
            self.originalSizeBytes = item.originalSizeBytes
            self.searchIndex = item.searchIndex
        }
    }

    enum ClipTextEditResult: Equatable, Sendable {
        case saved(ClipTextPayloadRevision)
        case savedCopy(ClipboardItem)
        case conflict
        case requiresPlainTextCopy
        case unavailable
        case failed
    }

    func editText(
        _ text: String,
        clipID: UUID,
        expectedRevision: ClipTextPayloadRevision
    ) async -> ClipTextEditResult {
        guard expectedRevision.id == clipID,
              expectedRevision.type == .text,
              !expectedRevision.isTruncated,
              !text.allSatisfy(\.isWhitespace),
              !historyWritesDisabled else { return .failed }
        guard !expectedRevision.hasRichContent, expectedRevision.richFilename == nil else {
            return .requiresPlainTextCopy
        }

        let storage = await Task.detached(priority: .userInitiated) { TextCapturePlan.make(for: text).storage }.value
        guard !Task.isCancelled else { return .failed }
        let content: String
        var blobFilename: String?
        var size: Int?
        var searchIndex: String?
        switch storage {
        case let .inline(value):
            content = value
        case let .fileBacked(preview, fullText, originalSize, index):
            guard let filename = await saveTextBlob(fullText) else { return .failed }
            content = preview
            blobFilename = filename
            size = originalSize
            searchIndex = index
        case .truncated:
            return .failed
        }

        func discardNewBlobIfUnreferenced() {
            guard let blobFilename else { return }
            let ref = ClipboardBlobReference(kind: .text, filename: blobFilename)
            let stillUsed = items.contains { $0.textFilename == blobFilename }
            if !stillUsed { blobStore.delete([ref]) }
        }

        guard !Task.isCancelled, !isHistoryLoadPending, !historyWritesDisabled,
              let index = items.firstIndex(where: { $0.id == clipID }),
              pendingDeletion?.items.contains(where: { $0.id == clipID }) != true else {
            discardNewBlobIfUnreferenced()
            return .unavailable
        }

        let existing = items[index]
        guard !existing.hasRichContent, existing.richFilename == nil else {
            discardNewBlobIfUnreferenced()
            return .requiresPlainTextCopy
        }
        guard ClipTextPayloadRevision(existing) == expectedRevision else {
            discardNewBlobIfUnreferenced()
            return .conflict
        }

        let replacement = ClipboardItem(
            id: existing.id,
            type: .text,
            timestamp: existing.timestamp,
            sourceApp: existing.sourceApp,
            textContent: content,
            textFilename: blobFilename,
            isPinned: existing.isPinned,
            isBookmarked: existing.isBookmarked,
            tags: existing.tags,
            ocrText: existing.ocrText,
            originalSizeBytes: size,
            searchIndex: searchIndex,
            aiTags: existing.aiTags,
            aiTitle: existing.aiTitle,
            aiEnrichedAt: existing.aiEnrichedAt,
            modifiedAt: max(.now, existing.modifiedAt.addingTimeInterval(0.001)),
            deviceOrigin: DeviceIdentity.current,
            annotationClocks: existing.annotationClocks ?? .init(allAt: existing.modifiedAt)
        )
        let replacementRevision = ClipTextPayloadRevision(replacement)
        items[index] = replacement

        guard let receipt = persist(notify: false) else {
            restoreFailedTextEdit(
                clipID: clipID,
                stagedRevision: replacementRevision,
                previous: existing
            )
            discardNewBlobIfUnreferenced()
            return .failed
        }

        switch await receipt.value() {
        case .success:
            let obsolete = ClipboardBlobCleanup.referencesToDelete(removing: [existing], keeping: items)
            if !obsolete.isEmpty { blobStore.delete(obsolete) }
            NotificationCenter.default.post(name: .yankLocalStoreDidChange, object: self)
            return .saved(replacementRevision)
        case .failure:
            restoreFailedTextEdit(
                clipID: clipID,
                stagedRevision: replacementRevision,
                previous: existing
            )
            discardNewBlobIfUnreferenced()
            return .failed
        }
    }

    func saveEditedPlainTextCopy(_ text: String, basedOn source: ClipboardItem) async -> ClipTextEditResult {
        guard !text.allSatisfy(\.isWhitespace), !historyWritesDisabled else { return .failed }
        let storage = await Task.detached(priority: .userInitiated) { TextCapturePlan.make(for: text).storage }.value
        guard !Task.isCancelled else { return .failed }
        let content: String
        var blobFilename: String?
        var size: Int?
        var searchIndex: String?
        switch storage {
        case let .inline(value):
            content = value
        case let .fileBacked(preview, fullText, originalSize, index):
            guard let filename = await saveTextBlob(fullText) else { return .failed }
            content = preview
            blobFilename = filename
            size = originalSize
            searchIndex = index
        case .truncated:
            return .failed
        }

        func discardNewBlobIfUnreferenced() {
            guard let blobFilename else { return }
            let ref = ClipboardBlobReference(kind: .text, filename: blobFilename)
            let stillUsed = items.contains { $0.textFilename == blobFilename }
            if !stillUsed { blobStore.delete([ref]) }
        }

        guard !Task.isCancelled, !isHistoryLoadPending, !historyWritesDisabled else {
            discardNewBlobIfUnreferenced()
            return .failed
        }

        let now = Date()
        let copy = ClipboardItem(
            id: UUID(),
            type: .text,
            timestamp: now,
            sourceApp: source.sourceApp,
            textContent: content,
            textFilename: blobFilename,
            tags: source.tags,
            originalSizeBytes: size,
            searchIndex: searchIndex,
            modifiedAt: now,
            deviceOrigin: DeviceIdentity.current
        )
        let copyRevision = ClipTextPayloadRevision(copy)
        items.insert(copy, at: 0)

        guard let receipt = persist(notify: false) else {
            removeStagedCopy(id: copy.id, stagedRevision: copyRevision)
            discardNewBlobIfUnreferenced()
            return .failed
        }

        switch await receipt.value() {
        case .success:
            if historyLimitCapResult() != nil {
                _ = applyHistoryLimit()
                persist(notify: false)
            }
            NotificationCenter.default.post(name: .yankLocalStoreDidChange, object: self)
            return .savedCopy(copy)
        case .failure:
            removeStagedCopy(id: copy.id, stagedRevision: copyRevision)
            discardNewBlobIfUnreferenced()
            return .failed
        }
    }

    private func restoreFailedTextEdit(
        clipID: UUID,
        stagedRevision: ClipTextPayloadRevision,
        previous: ClipboardItem
    ) {
        guard let currentIndex = items.firstIndex(where: { $0.id == clipID }) else { return }
        let live = items[currentIndex]
        guard ClipTextPayloadRevision(live) == stagedRevision else { return }
        let liveClock = live.annotationClocks.map { max($0.pinnedAt, max($0.bookmarkedAt, $0.tagsAt)) }
        let restoredModifiedAt = max(previous.modifiedAt, liveClock ?? previous.modifiedAt)
        items[currentIndex] = ClipboardItem(
            id: live.id,
            type: previous.type,
            timestamp: live.timestamp,
            sourceApp: previous.sourceApp,
            textContent: previous.textContent,
            textFilename: previous.textFilename,
            imageFilename: previous.imageFilename,
            richFilename: previous.richFilename,
            hasRichContent: previous.hasRichContent,
            isPinned: live.isPinned,
            isBookmarked: live.isBookmarked,
            tags: live.tags,
            ocrText: live.ocrText,
            isTruncated: previous.isTruncated,
            originalSizeBytes: previous.originalSizeBytes,
            searchIndex: previous.searchIndex,
            aiTags: live.aiTags,
            aiTitle: live.aiTitle,
            aiEnrichedAt: live.aiEnrichedAt,
            modifiedAt: restoredModifiedAt,
            deletedAt: live.deletedAt,
            deviceOrigin: previous.deviceOrigin,
            annotationClocks: live.annotationClocks
        )
    }

    private func removeStagedCopy(id: UUID, stagedRevision: ClipTextPayloadRevision) {
        guard let currentIndex = items.firstIndex(where: { $0.id == id }),
              ClipTextPayloadRevision(items[currentIndex]) == stagedRevision else { return }
        items.remove(at: currentIndex)
    }

    func clear() {
        if syncRoute == .icloud {
            CloudKitSyncService.requestHistoryClear(containerIdentifier: IOSCloudSyncController.containerID)
        }
        pendingDeletionCommitTask?.cancel()
        pendingDeletionCommitTask = nil
        pendingDeletion = nil
        heldElements = []
        removeItems(ids: Set(items.map(\.id)))
    }

    /// Applies the configured age-retention then history limit (call on launch and after a
    /// settings change). Expired unprotected clips are tombstoned so deletion propagates via
    /// sync; the limit only trims local storage — capped clips stay in the cloud.
    func enforceRetentionAndLimit() {
        guard !isHistoryLoadPending else {
            retentionPassOwed = true
            return
        }
        let result = ClipboardRetention.enforce(
            items: items,
            tombstones: tombstones,
            historyLimit: clipCeiling,
            retentionMinutes: effectiveRetentionMinutes,
            now: Date(),
            agesOutUnpushedTombstones: isSyncOff
        )
        guard result.didChange else {
            if retentionMinutes != projectedRetentionMinutes { publishKeyboardProjection() }
            return
        }
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        items = result.items
        tombstones = result.tombstones
        persist()
    }

    // MARK: - SyncableStore

    func markSyncStarted() {
        syncStatus = .syncing
        syncFailureKind = nil
        syncClipsReceived = nil
        if firstSyncState != .settled {
            firstSyncState = .syncing
        }
    }

    func markSyncSucceeded(at date: Date) {
        syncStatus = .healthy(lastSynced: date)
        syncFailureKind = nil
        syncClipsReceived = nil
        // Settle first sync on completion even when the pull applied no records.
        if firstSyncState != .settled {
            firstSyncState = .settled
        }
    }

    func markSyncProgress(clipsReceived: Int) {
        syncStatus = .syncing
        syncFailureKind = nil
        syncClipsReceived = clipsReceived
        if firstSyncState != .settled {
            firstSyncState = .syncing
        }
    }

    func markSyncFailed(_ message: String) {
        recordSyncFailure(message: message, kind: nil)
    }

    func markSyncFailure(_ failure: SyncFailure) {
        recordSyncFailure(message: failure.message, kind: failure.kind)
    }

    private func recordSyncFailure(message: String, kind: SyncFailureKind?) {
        // With no usable account no synced setting is coming to wait for.
        if kind == .signedOut || kind == .accountRestricted {
            markSyncedSettingsRead()
        }
        syncStatus = .failed(message: message)
        syncFailureKind = kind
        syncClipsReceived = nil
        if firstSyncState != .settled {
            firstSyncState = .failed(message: message)
        }
    }

    func markClipsWaiting(_ clips: [SyncWaitingClip]) {
        guard clips != waitingClips else { return }
        waitingClips = clips
    }

    func holdRetentionForSettings() {
        hasReadSyncedSettings = false
    }

    func markSyncedSettingsRead() {
        guard !hasReadSyncedSettings else { return }
        hasReadSyncedSettings = true
        enforceRetentionAndLimit()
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
        markSyncedSettingsRead()
        syncStatus = .localOnly(reason: reason)
        syncFailureKind = nil
        syncClipsReceived = nil
        // A first sync that never finished must not leave a spinner or a retry screen behind.
        if firstSyncState != .settled {
            firstSyncState = .idle
        }
        waitingClips = []
        encryptionStatus = nil
        // With sync off, tombstones past the retention horizon do not need to be pushed.
        enforceRetentionAndLimit()
    }

    func prepareForServerSync() {
        isSyncOff = false
        waitingClips = []
        encryptionStatus = nil
        holdRetentionForSettings()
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

    /// Skip unchanged assignments so echoes of local pushes do not redraw the list or write to disk.
    private func applyReconciledInMemory(_ canonical: [ClipboardItem]) -> ReconcileOutcome {
        let result = SyncReconcile.apply(
            canonical: canonical,
            replacing: items,
            historyLimit: clipCeiling,
            retentionMinutes: effectiveRetentionMinutes,
            now: Date()
        )
        let changed = SyncReconcile.changesPersistedState(result, items: items, tombstones: tombstones)
        guard changed else { return ReconcileOutcome(changed: false, expiredVisibleCount: 0) }
        if result.cappedVisibleCount > 0 {
            clipStoreLog.info(
                "Reconcile cap dropped \(result.cappedVisibleCount) clip(s); local limit is \(self.clipCeiling)."
            )
        }
        if result.expiredVisibleCount > 0 {
            clipStoreLog.info("Reconcile retention expired \(result.expiredVisibleCount) synced clip(s).")
        }
        blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        items = result.visibleItems
        tombstones = result.tombstones
        return ReconcileOutcome(changed: true, expiredVisibleCount: result.expiredVisibleCount)
    }

    private func settleFirstSyncUnlessPulling() {
        guard syncClipsReceived == nil else { return }
        markSyncSucceeded(at: Date())
    }

    func applyReconciled(_ canonical: [ClipboardItem]) {
        guard !isHistoryLoadPending else { return }
        let outcome = applyReconciledInMemory(canonical)
        settleFirstSyncUnlessPulling()
        if outcome.changed { persist(notify: outcome.expiredVisibleCount > 0) }
    }

    func applyReconciledDurably(_ canonical: [ClipboardItem]) throws {
        guard !historyWritesDisabled, !isHistoryLoadPending else { throw PersistenceError.writesDisabled }
        let outcome = applyReconciledInMemory(canonical)
        settleFirstSyncUnlessPulling()
        persist(notify: outcome.expiredVisibleCount > 0)
        try flushPendingWrites()
        releaseDeferredBlobDeletions(blobDeletionsAwaitingSnapshot)
    }

    func applyReconciledAwaitingDurability(_ canonical: [ClipboardItem]) async throws {
        guard !historyWritesDisabled, !isHistoryLoadPending else { throw PersistenceError.writesDisabled }
        guard let historyWriter else { throw PersistenceError.appGroupUnavailable }
        let outcome = applyReconciledInMemory(canonical)
        settleFirstSyncUnlessPulling()
        let batch = blobDeletionsAwaitingSnapshot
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

    private func releaseDeferredBlobDeletions(_ batch: Set<ClipboardBlobReference>) {
        let referencedBlobs = Set(items.flatMap { ClipboardBlobCleanup.references(in: $0) })
        deleteBlobReferences(Array(batch.subtracting(referencedBlobs)))
        blobDeletionsAwaitingSnapshot.subtract(batch)
    }

    func blobURL(for item: ClipboardItem) -> URL? {
        blobStore.url(for: item)
    }

    func pasteboardOriginMarkerForWrite(
        bundleIdentifier: String?
    ) -> IOSPasteboardOriginMarker? {
        appGroupContext?.pasteboardOriginMarkerForWrite(
            bundleIdentifier: bundleIdentifier
        )
    }

    func pasteboardHasMatchingOriginTag(
        bundleIdentifier: String?,
        pasteboardTypes: [String],
        readData: (String) -> Data?
    ) -> Bool {
        appGroupContext?
            .existingPasteboardOriginMarker(bundleIdentifier: bundleIdentifier)?
            .matches(pasteboardTypes: pasteboardTypes, readData: readData) ?? false
    }

    func blobURL(for reference: SyncBlobReference) -> URL? {
        blobStore.url(for: reference)
    }

    func writeBlob(_ data: Data, reference: SyncBlobReference) async throws {
        guard blobStore.isAvailable else { throw PersistenceError.appGroupUnavailable }
        try await blobStore.write(data, reference: reference)
    }

    func deleteBlob(_ reference: SyncBlobReference) {
        blobStore.delete(reference)
    }

    private func deleteBlobReferences(_ references: [ClipboardBlobReference]) {
        blobStore.delete(references)
    }

    @discardableResult
    private func applyHistoryLimit(
        deferBlobDeletion: Bool = false
    ) -> [ClipboardBlobReference] {
        guard let result = historyLimitCapResult() else { return [] }
        if !deferBlobDeletion {
            blobDeletionsAwaitingSnapshot.formUnion(result.blobReferencesToDelete)
        }
        items = result.items
        return result.blobReferencesToDelete
    }

    private func historyLimitCapResult() -> ClipboardRetention.CapResult? {
        guard clipCeiling > 0, items.count > clipCeiling else { return nil }
        let result = ClipboardRetention.cap(items, limit: clipCeiling)
        return result.items == items ? nil : result
    }

    private func protectExistingHistoryFiles() {
        let fileManager = FileManager.default
        for url in [historyURL, tombstonesURL].compactMap({ $0 })
            where fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
            } catch {
                storageFaults.insert(.folderSetup)
                clipStoreLog.error("Failed to set iOS history data-protection class: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Persistence

    /// Check for an existing history before the loader can replay a pending write and create the file.
    private func historyFileExistsOrIsPending() -> Bool {
        guard let historyURL else { return true }
        let fileManager = FileManager.default
        return fileManager.fileExists(atPath: historyURL.path)
            || fileManager.fileExists(
                atPath: HistorySnapshotTransaction.transactionURL(for: historyURL).path
            )
    }

    private func applyLoadResult(
        _ result: Result<HistorySnapshotLoader.Snapshot, HistorySnapshotLoader.LoadError>,
        historyFileExisted: Bool
    ) {
        switch result {
        case .success(let snapshot):
            assert(items.isEmpty && tombstones.isEmpty, "History changed before it finished loading.")
            items = snapshot.items
            tombstones = snapshot.tombstones
            heldElements = snapshot.heldElements
            if !historyFileExisted {
                markPullPositionRestartPending()
            }
        case .failure(let error):
            storageFaults.insert(Self.fault(for: error))
            clipStoreLog.error("Failed to load iOS history snapshot: \(error.localizedDescription)")
        }
        refreshStorageState()
    }

    private static func fault(for error: HistorySnapshotLoader.LoadError) -> StorageFault {
        switch error {
        case .unreadableHistory, .unreadableTombstones, .unreadableTransaction:
            .unreadableHistory
        case .corruptHistory, .corruptTombstones, .corruptTransaction, .transactionRecoveryFailed:
            .unusableHistory
        }
    }

    /// A missing history file invalidates the CloudKit download position. Persist that signal before creating the empty snapshot.
    private func markPullPositionRestartPending() {
        UserDefaults.standard.set(true, forKey: Self.pullPositionRestartPendingKey)
        persist(notify: false)
    }

    func reconcileBackupExclusionInBackground() {
        // The load may still be replaying an interrupted write to these files; `hydrate()` runs
        // this once it has finished.
        guard let backupExclusion, !isHistoryLoadPending else { return }
        Task.detached(priority: .utility) {
            backupExclusion.reconcile()
        }
    }

    /// Reapply backup exclusion after writes because a replacement can lose the file's flag.
    private var reconcileBackupExclusionAfterWrite: (@Sendable () -> Void)? {
        guard let backupExclusion else { return nil }
        return { backupExclusion.reconcile() }
    }

    /// Wait for a successful load and sweep before capture or sync can add blobs.
    private func sweepOrphanBlobs() {
        let referenced = Set(items.flatMap { ClipboardBlobCleanup.references(in: $0) }.map(\.filename))
        let removedCount = blobStore.sweepOrphans(referenced: referenced)
        if removedCount > 0 {
            clipStoreLog.info("Removed \(removedCount) orphaned iOS blob file(s) at launch.")
        }
    }

    /// Stop keeping an element once a readable clip or a newer deletion record supersedes it, so a
    /// kept copy never doubles a live clip or brings back a deleted one.
    private func releaseHeldElements() {
        let kept = HeldHistoryElement.kept(
            heldElements,
            tombstones: tombstones,
            liveIDs: Set(items.map(\.id))
        )
        if kept != heldElements { heldElements = kept }
    }

    private var afterSuccessfulHistoryWrite: @Sendable () -> Void {
        let reconcile = reconcileBackupExclusionAfterWrite
        let shouldReloadWidget = !IOSAppLock.shared.isEnabled
        return {
            reconcile?()
            if shouldReloadWidget {
                Self.reloadPinnedWidgetTimeline()
            }
        }
    }

    private nonisolated static func reloadPinnedWidgetTimeline() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: "com.thepatientzero.yank.pinned-clips")
        #endif
    }

    /// Snapshot on the calling (main) actor, then build and encode both the canonical snapshot
    /// and bounded keyboard projection on the writer's utility queue. The local-change
    /// notification (which schedules a sync push) is thread-agnostic on the receiver.
    @discardableResult
    private func persist(notify: Bool = true) -> HistorySnapshotWriteReceipt? {
        guard !historyWritesDisabled, !isHistoryLoadPending, let historyWriter else {
            clipStoreLog.error("Skipped iOS history save because the on-disk snapshot has not loaded.")
            return nil
        }
        releaseHeldElements()
        if pruneSources() {
            Task { [weak self] in
                do { try await self?.flushSources() }
                catch { clipStoreLog.error("Could not prune clip sources.") }
            }
        }
        let projectionURL = appGroupContext?.keyboardProjectionURL
        let pinnedWidgetURL = IOSAppLock.shared.isEnabled ? nil : appGroupContext?.pinnedWidgetProjectionURL
        if projectionURL != nil { projectedRetentionMinutes = retentionMinutes }
        let receipt = historyWriter.scheduleSave(
            items: items,
            preservedElements: heldElements,
            tombstones: tombstones,
            keyboardProjectionURL: projectionURL,
            keyboardRetentionMinutes: projectedRetentionMinutes,
            pinnedWidgetProjectionURL: pinnedWidgetURL,
            afterSuccessfulWrite: afterSuccessfulHistoryWrite,
            onKeyboardProjectionError: { error in
                clipStoreLog.error("Failed to publish keyboard history: \(error.localizedDescription)")
            },
            onPinnedWidgetProjectionError: { error in
                clipStoreLog.error("Failed to publish pinned widget history: \(error.localizedDescription)")
            }
        )
        latestHistoryWriteReceipt = receipt
        releaseBlobsOnceDurable(after: receipt)
        if notify {
            NotificationCenter.default.post(name: .yankLocalStoreDidChange, object: self)
        }
        return receipt
    }

    /// A write may release only the blobs in its own deletion batch after it reaches disk. Failed batches stay queued.
    private func releaseBlobsOnceDurable(after receipt: HistorySnapshotWriteReceipt) {
        let batch = blobDeletionsAwaitingSnapshot
        guard !batch.isEmpty else { return }
        Task { [weak self] in
            guard case .success = await receipt.value() else { return }
            guard let self, !self.historyWritesDisabled else { return }
            self.releaseDeferredBlobDeletions(batch)
        }
    }

    /// Flush before returning control to iOS because the extension or intent can be suspended.
    func flushPendingWrites() throws {
        guard !historyWritesDisabled else { throw PersistenceError.writesDisabled }
        guard let historyWriter else { throw PersistenceError.appGroupUnavailable }
        try historyWriter.flush().get()
    }

    /// The receipt covers both history and tombstones because iOS writes without debouncing.
    func flushPendingWritesBeforeSuspension() async throws {
        guard !historyWritesDisabled else { throw PersistenceError.writesDisabled }
        guard historyWriter != nil else { throw PersistenceError.appGroupUnavailable }

        while let receipt = latestHistoryWriteReceipt {
            try Task.checkCancellation()
            let result = await receipt.value()
            try Task.checkCancellation()
            guard latestHistoryWriteReceipt === receipt else { continue }
            try result.get()
            return
        }
    }

    func flushServerWakeWrites() async throws {
        guard let receipt = latestHistoryWriteReceipt else { return }
        try await receipt.value().get()
    }

    private func publishKeyboardProjection() {
        guard let appGroupContext, let historyWriter else { return }
        projectedRetentionMinutes = retentionMinutes
        historyWriter.scheduleKeyboardProjection(
            items: items,
            to: appGroupContext.keyboardProjectionURL,
            retentionMinutes: retentionMinutes,
            onError: { [weak self] error in
                clipStoreLog.error("Failed to publish keyboard history: \(error.localizedDescription)")
                Task { @MainActor [weak self] in
                    self?.storageFaults.insert(.keyboardProjection)
                    self?.refreshStorageState()
                }
            },
            afterWrite: reconcileBackupExclusionAfterWrite
        )
    }

    func publishPinnedWidgetProjection() {
        guard let appGroupContext, let historyWriter else { return }
        if IOSAppLock.shared.isEnabled {
            historyWriter.schedulePinnedWidgetProjectionClear(
                at: appGroupContext.pinnedWidgetProjectionURL,
                onError: { error in
                    clipStoreLog.error("Failed to publish pinned widget history: \(error.localizedDescription)")
                },
                afterWrite: afterSuccessfulHistoryWrite
            )
            return
        }
        historyWriter.schedulePinnedWidgetProjection(
            items: items,
            to: appGroupContext.pinnedWidgetProjectionURL,
            onError: { error in
                clipStoreLog.error("Failed to publish pinned widget history: \(error.localizedDescription)")
            },
            afterWrite: afterSuccessfulHistoryWrite
        )
    }
}
