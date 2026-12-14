// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import AppKit
import Observation

@MainActor
@Observable
final class ClipboardStore {
    enum PersistenceError: LocalizedError {
        case writesDisabled

        var errorDescription: String? {
            "History writes are disabled because the saved snapshot could not be loaded."
        }
    }

    var items: [ClipboardItem] = [] {
        didSet {
            filterCache.invalidate()
            cachedTags = ClipboardMutations.allTags(items)
            changeToken &+= 1
        }
    }
    private(set) var lastInsertedClipID: UUID?
    var expiringClips: [ExpiringClipboardClip] = []
    @ObservationIgnored var expiringClipSweep: Task<Void, Never>?
    private(set) var expiringClipRevision = 0

    func expiringClipsDidChange(inserted: UUID? = nil) {
        if let inserted { lastInsertedClipID = inserted }
        else { expiringClipRevision &+= 1 }
        changeToken &+= 1
    }

    /// The composition root supplies a snapshot of the current capture settings.
    var captureSettings: CaptureSettings {
        didSet {
            guard captureSettings != oldValue else { return }
            // Apply retention changes immediately so they take effect even if nothing else is copied.
            pruneExpired()
        }
    }

    /// Do not present an empty history until the on-disk load completes.
    private(set) var hasLoaded = false

    private(set) var storageUnavailable = false

    var syncStatus: SyncStatus = .localOnly(reason: .notProvisioned) {
        didSet { isSyncOff = ClipboardRetention.isSyncOff(syncStatus) }
    }

    /// Whether sync has reported that it is off. False until it does, however the status starts,
    /// so a launch with sync on never ages out a delete that has not been pushed yet.
    @ObservationIgnored private(set) var isSyncOff = false

    var syncFailureKind: SyncFailureKind?

    /// Clip records iCloud has delivered so far in a pull that spans several pages; nil otherwise.
    var syncClipsReceived: Int?

    var waitingClips: [SyncWaitingClip] = []

    var encryptionStatus: SyncEncryptionStatus?

    @ObservationIgnored var tombstones: [UUID: Date] = [:]
    @ObservationIgnored var historyWritesDisabled = false
    /// Keep unreferenced blobs until a durable snapshot omits them. Failed writes leave them queued.
    @ObservationIgnored var blobDeletionsAwaitingSnapshot: Set<ClipboardBlobReference> = []

    /// The newest scheduled snapshot write. A sync pull that changed nothing still waits for it,
    /// and retries it if it failed, so it never reports success over a state that is not on disk.
    @ObservationIgnored var latestHistoryWriteReceipt: HistorySnapshotWriteReceipt?

    /// Bumped whenever the watcher's consecutive-repeat suppression must start over: a delete is
    /// enqueued, history is cleared, or a capture was not saved. The watcher compares it with the
    /// value it recorded, so a user who deletes a clip and copies the same text again keeps the copy.
    @ObservationIgnored private(set) var captureResetRevision = 0

    var pendingDeletion: PendingDeletion? {
        didSet { filterCache.invalidate() }
    }

    private(set) var changeToken = 0

    /// Cache the filtered history because views read it on every render.
    @ObservationIgnored var filterCache = ClipFilterCache()

    /// Per-id memo of file sizes. Clipboard blobs are immutable for a stable item id.
    @ObservationIgnored var sizeCache: [UUID: Int] = [:]

    /// Cache the tag list because views read it several times per render.
    @ObservationIgnored var cachedTags: [String] = []

    var maxItems: Int { captureSettings.historyLimit }

    /// History elements this build cannot read (for example written by another version). They
    /// are written back unchanged on every save and their files are never deleted. Observed so
    /// the history window can tell the user.
    var heldElements: [HeldHistoryElement] = [] {
        didSet { blobStore.protectedFilenames = Set(heldElements.flatMap(\.filenames)) }
    }

    var heldClipCount: Int { heldElements.count }

    @ObservationIgnored let blobStore: ClipBlobStore

    private(set) var rememberClipSources: Bool
    private(set) var includesHistoryInBackups: Bool
    @ObservationIgnored private let backupDefaults: UserDefaults?
    private var clipSources = ClipSourceStore()
    @ObservationIgnored private var clipSourceRevision = 0
    @ObservationIgnored private var clipSourceLookups: [UUID: Task<Void, Never>] = [:]

    private var clipSourceFile: ClipSourceFile {
        ClipSourceFile(directory: blobStore.storageDirectory.appendingPathComponent("ClipSources", isDirectory: true))
    }

    /// Throttle capture-triggered expiry passes. Explicit retention requests bypass the time gate.
    @ObservationIgnored private var lastExpirySweep: Date = .distantPast

    /// Wakes the store when the oldest unprotected clip passes the window, so a clip expires on
    /// time even when nothing is copied.
    @ObservationIgnored private var expirySweepTask: Task<Void, Never>?

    /// While true, age retention waits until sync has read the synced settings once in this
    /// process. This device's own retention window can be stale: a clip expired under it is
    /// deleted on every device, including clips the user chose to keep from another device.
    /// Set before the history loads; clearing it runs the pass that was held back.
    @ObservationIgnored private var retentionHeldForSettings = false
    var isRetentionHeldForSettings: Bool {
        get { retentionHeldForSettings }
        set {
            let wasHeld = retentionHeldForSettings
            retentionHeldForSettings = newValue
            if wasHeld, !newValue { pruneExpired() }
        }
    }

    func resumeRetentionAfterLeavingServer() {
        retentionHeldForSettings = false
        scheduleExpirySweep(at: nextExpiry())
    }

    private static let expirySweepInterval: TimeInterval = 60

    @ObservationIgnored lazy var historyWriter = HistorySnapshotWriter(
        historyURL: historyFileURL,
        tombstonesURL: tombstonesFileURL,
        writeOptions: ClipBlobStore.writeOptions,
        filePermissions: ClipBlobStore.filePermissions,
        fileProtection: ClipBlobStore.fileProtection,
        debounce: .milliseconds(300),
        queueLabel: "com.yank.save",
        onError: { error in Log.store.error("Failed to save history: \(error.localizedDescription)") }
    )

    private var historyFileURL: URL {
        blobStore.storageDirectory.appendingPathComponent("history.json")
    }

    private var tombstonesFileURL: URL {
        blobStore.storageDirectory.appendingPathComponent("tombstones.json")
    }

    /// Disable history writes until hydration so an empty in-memory list cannot replace the saved file.
    @ObservationIgnored private(set) var isHistoryLoadPending = false

    @ObservationIgnored private var hydrateTask: Task<Void, Never>?

    /// Call and await `hydrate()` before using a store opened with deferred loading.
    init(
        settings: CaptureSettings,
        storageDirectory: URL? = nil,
        deferHistoryLoad: Bool = false,
        rememberClipSources: Bool = true
    ) {
        self.captureSettings = settings
        self.blobStore = ClipBlobStore(storageDirectoryOverride: storageDirectory)
        self.rememberClipSources = rememberClipSources
        let backupDefaults: UserDefaults? = storageDirectory == nil ? .standard : nil
        self.backupDefaults = backupDefaults
        self.includesHistoryInBackups = backupDefaults?.bool(forKey: SettingsKeys.includeHistoryInBackups) ?? false
        if !blobStore.ensureDirectoriesExist(includesHistoryInBackups: includesHistoryInBackups) {
            storageUnavailable = true
        }
        if deferHistoryLoad {
            isHistoryLoadPending = true
            return
        }
        applyLoadResult(HistorySnapshotLoader.load(historyURL: historyFileURL, tombstonesURL: tombstonesFileURL))
        if rememberClipSources { clipSources = clipSourceFile.load() }
        finishLaunchLoad()
    }

    func setIncludesHistoryInBackups(_ included: Bool) throws {
        try blobStore.setIncludesHistoryInBackups(included)
        backupDefaults?.set(included, forKey: SettingsKeys.includeHistoryInBackups)
        includesHistoryInBackups = included
    }

    /// Concurrent and repeated callers share one load.
    func hydrate() async {
        if let hydrateTask {
            await hydrateTask.value
            return
        }
        guard isHistoryLoadPending else { return }
        let historyURL = historyFileURL
        let tombstonesURL = tombstonesFileURL
        let sourceFile = clipSourceFile
        let shouldLoadSources = rememberClipSources
        let sourceRevision = clipSourceRevision
        let task = Task { @MainActor in
            let (result, sources) = await Task.detached(priority: .userInitiated) {
                let history = HistorySnapshotLoader.load(historyURL: historyURL, tombstonesURL: tombstonesURL)
                return (history, shouldLoadSources ? sourceFile.load() : ClipSourceStore())
            }.value
            if self.clipSourceRevision == sourceRevision { self.clipSources = sources }
            // Cleared first, so everything below that persists is not swallowed by the guard.
            self.isHistoryLoadPending = false
            self.applyLoadResult(result)
            self.finishLaunchLoad()
        }
        hydrateTask = task
        await task.value
    }

    private func finishLaunchLoad() {
        pruneExpired()
        if !rememberClipSources {
            clipSourceFile.save(clipSources)
        } else if !historyWritesDisabled {
            pruneClipSources()
        }
        sweepOrphanedBlobsAtLaunch()
        hasLoaded = true
    }

    /// Apply age retention, the local history cap, and tombstone pruning. Explicit calls
    /// (launch, `captureSettings` change) bypass the capture-path time gate.
    func pruneExpired() {
        if applyRetentionAndLimit(now: Date()) { persist() }
    }

    /// Sweep only after a successful history load and before capture or sync can create blobs.
    private func sweepOrphanedBlobsAtLaunch() {
        guard !historyWritesDisabled else { return }
        guard let present = blobStore.allBlobReferences() else { return }
        let referenced = Set(items.flatMap { ClipboardBlobCleanup.references(in: $0) })
        let orphaned = present.subtracting(referenced)
        guard !orphaned.isEmpty else { return }
        blobStore.deleteBlobReferences(Array(orphaned))
        Log.store.info("Removed \(orphaned.count) orphaned blob file(s) at launch.")
    }

    // MARK: - Public API

    /// Returns whether the capture was saved (or merged into an existing clip). `false` means
    /// nothing durable changed, so the caller must not treat the content as applied.
    @discardableResult
    func add(
        _ item: ClipboardItem, observedAt: Date? = nil, sourceRequest: ClipSourceRequest? = nil
    ) -> Bool {
        guard !isHistoryLoadPending else { return reportCaptureResult(saved: false) }
        let stamped = stampOrigin(on: item)
        guard !refreshDuplicateIfPresent(stamped, sourceRequest: sourceRequest) else {
            return reportCaptureResult(saved: !historyWritesDisabled)
        }

        insert(stamped, observedAt: observedAt, sourceRequest: sourceRequest)
        return reportCaptureResult(saved: !historyWritesDisabled)
    }

    /// Resolve duplicates before writing blobs. Cancellation removes written files, and the serial capture queue preserves insertion order.
    @discardableResult
    func addCaptured(
        _ item: ClipboardItem,
        primaryBlob: ClipboardCapturePrimaryBlob?,
        richArchive: PasteboardArchive?,
        observedAt: Date? = nil,
        sourceRequest: ClipSourceRequest? = nil
    ) async -> Bool {
        await hydrate()
        var stamped = stampOrigin(on: item)
        if primaryBlob == nil, refreshDuplicateIfPresent(stamped, sourceRequest: sourceRequest) {
            return reportCaptureResult(saved: !historyWritesDisabled)
        }

        if primaryBlob != nil || richArchive != nil {
            guard let persisted = await blobStore.persistCaptureBlobs(
                primary: primaryBlob,
                richArchive: richArchive
            ) else {
                return reportCaptureResult(saved: false)
            }
            guard !Task.isCancelled else {
                await blobStore.discardCaptureBlobs(persisted)
                return reportCaptureResult(saved: false)
            }
            stamped = applying(persisted, to: stamped)
        }

        insert(stamped, observedAt: observedAt, sourceRequest: sourceRequest)
        return reportCaptureResult(saved: !historyWritesDisabled)
    }

    func keepExpiring(_ item: ClipboardItem, pinned: Bool = false) async -> Bool {
        await hydrate()
        guard !Task.isCancelled, !historyWritesDisabled, !storageUnavailable,
              let entry = expiringClip(for: item) else { return false }

        var kept = stampOrigin(on: entry.item)
        kept.expiration = nil
        kept.isPinned = pinned
        let primaryBlob = entry.image.map(ClipboardCapturePrimaryBlob.image)
        if primaryBlob != nil || entry.archive != nil {
            guard let persisted = await blobStore.persistCaptureBlobs(primary: primaryBlob, richArchive: entry.archive)
            else { return false }
            guard !Task.isCancelled, !historyWritesDisabled, !storageUnavailable, expiringClip(for: item) != nil else {
                await blobStore.discardCaptureBlobs(persisted)
                return false
            }
            kept = applying(persisted, to: kept)
        }

        let now = Date.now
        kept.timestamp = now
        kept.modifiedAt = now
        kept.annotationClocks = .init(allAt: now)
        removeExpiringClips(among: [item.id], keeping: true)
        insert(kept, observedAt: now, sourceRequest: nil)
        return true
    }

    private func reportCaptureResult(saved: Bool) -> Bool {
        if !saved { captureResetRevision += 1 }
        return saved
    }

    func resetCaptureSuppression() {
        captureResetRevision += 1
    }

    var sourcesForSync: ClipSourceStore? {
        rememberClipSources && !isHistoryLoadPending ? clipSources : nil
    }

    func replaceSourcesForSync(_ sources: ClipSourceStore) throws {
        guard sourcesForSync != nil, !historyWritesDisabled else { throw PersistenceError.writesDisabled }
        try clipSourceFile.saveDurably(sources)
        clipSources = sources
    }

    func clipSource(for id: UUID) -> ClipSource? {
        guard rememberClipSources,
              pendingDeletion?.items.contains(where: { $0.id == id }) != true else { return nil }
        return clipSources.source(for: id)
    }

    func setRememberClipSources(_ enabled: Bool) throws {
        guard rememberClipSources != enabled else { return }
        if !enabled {
            rememberClipSources = false
            cancelClipSourceLookups()
            clipSources = ClipSourceStore()
        }
        defer { NotificationCenter.default.post(name: .yankClipSourcesChanged, object: self) }
        // Retry any failed removal before allowing old locations to load again.
        try clipSourceFile.saveDurably(clipSources)
        rememberClipSources = enabled
    }

    func makeClipSourceRequest(pid: pid_t?) -> ClipSourceRequest? {
        guard rememberClipSources else { return nil }
        return ClipSourceRequest(
            pid: pid, deadline: ContinuousClock.now + ClipSourceReader.timeLimit, revision: clipSourceRevision
        )
    }

    func cancelClipSourceLookups() {
        clipSourceRevision &+= 1
        for lookup in clipSourceLookups.values { lookup.cancel() }
        clipSourceLookups.removeAll()
    }

    private func refreshClipSource(for id: UUID, request: ClipSourceRequest?) {
        guard let request, rememberClipSources, request.revision == clipSourceRevision,
              !historyWritesDisabled, items.contains(where: { $0.id == id }) else { return }
        clipSourceLookups.removeValue(forKey: id)?.cancel()
        if clipSources.remove(id) {
            clipSourceFile.save(clipSources)
            NotificationCenter.default.post(name: .yankClipSourcesChanged, object: self)
        }
        guard let pid = request.pid, ContinuousClock.now < request.deadline else { return }

        clipSourceLookups[id] = Task.detached(priority: .utility) { [weak self] in
            let source = ClipSourceReader.read(pid: pid, deadline: request.deadline)
            await self?.finishClipSourceLookup(source, for: id)
        }
    }

    private func finishClipSourceLookup(_ source: ClipSource?, for id: UUID) {
        // A cancelled lookup may finish after a refresh already registered its replacement.
        guard !Task.isCancelled else { return }
        clipSourceLookups[id] = nil
        guard let source, clipSources.set(source, for: id) else { return }
        clipSourceFile.save(clipSources)
        NotificationCenter.default.post(name: .yankClipSourcesChanged, object: self)
    }

    private func pruneClipSources() {
        guard !clipSources.isEmpty || !clipSourceLookups.isEmpty else { return }
        let retainedIDs = Set(items.map(\.id)).union(heldElements.map(\.id))
        for id in clipSourceLookups.keys where !retainedIDs.contains(id) {
            clipSourceLookups.removeValue(forKey: id)?.cancel()
        }
        if clipSources.keepOnly(retainedIDs) { clipSourceFile.save(clipSources) }
    }

    private func stampOrigin(on item: ClipboardItem) -> ClipboardItem {
        var stamped = item
        if stamped.deviceOrigin.isEmpty { stamped.deviceOrigin = DeviceIdentity.current }
        if stamped.deviceName == nil { stamped.deviceName = ThisMac.name }
        return stamped
    }

    private func refreshDuplicateIfPresent(
        _ item: ClipboardItem, sourceRequest: ClipSourceRequest?
    ) -> Bool {
        // Collapse only complete, plain, byte-identical inline text. Refresh the newest
        // matching capture while retaining its stable identity and annotations; older
        // pre-existing duplicates remain untouched for forward-compatible history handling.
        // A clip waiting out its undo window is not a match: the fresh copy must outlive it.
        guard case .refresh(let existingID) = DuplicateCaptureDecision.decide(
            for: item,
            in: items,
            pending: pendingDeletion
        ) else {
            return false
        }
        _ = ClipboardMutations.refreshDuplicateCapture(
            existingID: existingID,
            with: item,
            in: &items
        )
        persist()
        refreshClipSource(for: existingID, request: sourceRequest)
        signalCapture()
        return true
    }

    private func applying(
        _ persisted: PersistedClipboardCaptureBlobs,
        to item: ClipboardItem
    ) -> ClipboardItem {
        ClipboardItem(
            id: item.id,
            type: item.type,
            timestamp: item.timestamp,
            sourceApp: item.sourceApp,
            textContent: item.textContent,
            textFilename: persisted.primaryKind == .text
                ? persisted.primaryFilename
                : item.textFilename,
            imageFilename: persisted.primaryKind == .image
                ? persisted.primaryFilename
                : item.imageFilename,
            richFilename: persisted.richFilename ?? item.richFilename,
            hasRichContent: item.hasRichContent,
            isPinned: item.isPinned,
            isBookmarked: item.isBookmarked,
            tags: item.tags,
            ocrText: item.ocrText,
            isTruncated: item.isTruncated,
            originalSizeBytes: item.originalSizeBytes,
            searchIndex: item.searchIndex,
            aiTags: item.aiTags,
            aiTitle: item.aiTitle,
            aiEnrichedAt: item.aiEnrichedAt,
            modifiedAt: item.modifiedAt,
            deletedAt: item.deletedAt,
            deviceOrigin: item.deviceOrigin,
            annotationClocks: item.annotationClocks,
            deviceName: item.deviceName
        )
    }

    private func insert(_ item: ClipboardItem, observedAt: Date?, sourceRequest: ClipSourceRequest?) {
        tombstones.removeValue(forKey: item.id)
        lastInsertedClipID = observedAt == nil ? nil : item.id
        items.insert(item, at: 0)

        _ = applyHistoryLimit()

        _ = sweepExpiredOnCapture(now: Date())
        persist()
        refreshClipSource(for: item.id, request: sourceRequest)
        signalCapture()
    }

    private func signalCapture() {
        Feedback.emit(.capture)
        NotificationCenter.default.post(name: .yankDidCapture, object: nil)
    }

    // MARK: - Private

    private func applyLoadResult(_ result: Result<HistorySnapshotLoader.Snapshot, HistorySnapshotLoader.LoadError>) {
        switch result {
        case .success(let snapshot):
            // Hydration replaces an empty state because changes are blocked until the saved history loads.
            assert(items.isEmpty && tombstones.isEmpty, "History changed before it finished loading.")
            items = snapshot.items
            tombstones = snapshot.tombstones
            heldElements = snapshot.heldElements
        case .failure(let error):
            storageUnavailable = true
            historyWritesDisabled = true
            Log.store.error("Failed to load history snapshot: \(error.localizedDescription)")
        }
    }

    func blobURL(for item: ClipboardItem) -> URL? {
        blobStore.blobURL(for: item)
    }

    private func itemsSubjectToHistoryLimits() -> [ClipboardItem] {
        guard let pending = pendingDeletion else { return items }
        let hidden = Set(pending.items.map(\.id))
        guard !hidden.isEmpty else { return items }
        return items.filter { !hidden.contains($0.id) }
    }

    @discardableResult
    private func applyHistoryLimit() -> Bool {
        let counted = itemsSubjectToHistoryLimits()
        guard maxItems > 0, counted.count > maxItems else { return false }
        let result = ClipboardRetention.cap(counted, limit: maxItems)
        let next = retainingPendingUndo(result.items, from: items)
        guard next != items else { return false }
        blobDeletionsAwaitingSnapshot.formUnion(blobReferencesNotHeldForPendingUndo(result.blobReferencesToDelete))
        items = next
        return true
    }

    @discardableResult
    private func applyRetentionAndLimit(now: Date) -> Bool {
        let result = ClipboardRetention.enforce(
            items: itemsSubjectToHistoryLimits(),
            tombstones: tombstones,
            historyLimit: maxItems,
            retentionMinutes: isRetentionHeldForSettings ? 0 : captureSettings.retentionMinutes,
            now: now,
            agesOutUnpushedTombstones: isSyncOff && !isRetentionHeldForSettings
        )
        defer { scheduleExpirySweep(at: nextExpiry()) }
        guard result.didChange else { return false }
        blobDeletionsAwaitingSnapshot.formUnion(blobReferencesNotHeldForPendingUndo(result.blobReferencesToDelete))
        items = retainingPendingUndo(result.items, from: items)
        tombstones = result.tombstones
        return true
    }

    private func blobReferencesNotHeldForPendingUndo(
        _ references: [ClipboardBlobReference]
    ) -> [ClipboardBlobReference] {
        guard let pending = pendingDeletion, !references.isEmpty else { return references }
        let held = Set(pending.items.flatMap { ClipboardBlobCleanup.references(in: $0) })
        guard !held.isEmpty else { return references }
        return references.filter { !held.contains($0) }
    }

    private func nextExpiry() -> Date? {
        guard !isRetentionHeldForSettings else { return nil }
        return ClipboardRetention.nextExpiry(of: items, retentionMinutes: captureSettings.retentionMinutes)
    }

    private func scheduleExpirySweep(at date: Date?) {
        expirySweepTask?.cancel()
        expirySweepTask = nil
        guard let date else { return }
        let delay = max(date.timeIntervalSinceNow, Self.expirySweepInterval)
        expirySweepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.expirySweepTask = nil
            self.pruneExpired()
        }
    }

    @discardableResult
    private func sweepExpiredOnCapture(now: Date) -> Bool {
        if now.timeIntervalSince(lastExpirySweep) < Self.expirySweepInterval {
            if expirySweepTask == nil {
                scheduleExpirySweep(at: lastExpirySweep.addingTimeInterval(Self.expirySweepInterval))
            }
            return false
        }
        lastExpirySweep = now
        return applyRetentionAndLimit(now: now)
    }

    func recordTombstones(_ newTombstones: [UUID: Date]) {
        for (id, date) in newTombstones {
            tombstones[id] = date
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

    @discardableResult
    func persist(notify: Bool = true) -> HistorySnapshotWriteReceipt? {
        guard !historyWritesDisabled, !isHistoryLoadPending else {
            Log.store.error("Skipped history save because the on-disk snapshot has not loaded.")
            return nil
        }
        releaseHeldElements()
        pruneClipSources()
        scheduleExpirySweep(at: nextExpiry())
        let receipt = historyWriter.scheduleSave(
            items: items,
            preservedElements: heldElements,
            tombstones: tombstones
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

    /// Flush before the process exits so a debounced write can finish.
    func flushPendingWrites() {
        guard !historyWritesDisabled else { return }
        historyWriter.flush()
    }
}

extension ClipboardStore: SyncableStore {}
extension ClipboardStore: SyncEncryptionStatusReporting {}
extension ClipboardStore: SyncIssueReporting {}
extension ClipboardStore: PendingDeletionReporting {}

extension ClipboardStore: ClipSourceSyncStore {}
