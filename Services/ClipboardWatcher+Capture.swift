// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class ClipboardWatcher {
    private(set) var isPaused = false

    private let store: ClipboardStore

    var captureSettings: CaptureSettings {
        didSet {
            if captureSettings.excludedBundleIDs != oldValue.excludedBundleIDs { eligibleText = nil }
        }
    }

    private var timer: Timer?
    private var wantsWatching = false
    private var lastChangeCount: Int = 0
    private var eligibleText: (generation: Int, text: String)?
    @ObservationIgnored private let captureQueue = SerialCaptureQueue<PreparedClipboardChange>()
    private var changeSuppression = PasteboardChangeSuppression()
    @ObservationIgnored private var autoClearTask: Task<Void, Never>?

    /// Apps that were in front since the previous poll. The excluded-app check reads this window
    /// instead of only the app in front when the poll notices a change, so switching away from an
    /// excluded app right after copying cannot attribute the copy to the next app.
    @ObservationIgnored private var lastActivatedBundleID: String?
    @ObservationIgnored private var recentFrontmostBundleIDs: Set<String> = []

    /// Some apps re-assert pasteboard ownership with byte-identical content (lazy-promise
    /// re-declares, activation rewrites), bumping `changeCount` without a user copy; durable
    /// dedup misses those for rich/image/file captures, so drop repeats of the last-applied content.
    /// Plain text is dropped only inside a short window, so deliberate repeat copies still count.
    private var repeatGuard = ClipboardRepeatGuard()

    private static let pollInterval: TimeInterval = 0.5

    nonisolated static let maxImageInputBytes = 32 * 1024 * 1024
    nonisolated static let maxRasterPixels: Int64 = 40_000_000

    private let pasteboardName: NSPasteboard.Name
    private var pasteboard: NSPasteboard { NSPasteboard(name: pasteboardName) }

    var currentEligibleText: String? {
        guard !isPaused, let eligibleText, eligibleText.generation == pasteboard.changeCount else { return nil }
        return eligibleText.text
    }

    init(
        store: ClipboardStore,
        settings: CaptureSettings,
        pasteboardName: NSPasteboard.Name = .general
    ) {
        self.store = store
        self.captureSettings = settings
        self.pasteboardName = pasteboardName
        self.lastChangeCount = NSPasteboard(name: pasteboardName).changeCount

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleIgnoreNextChange(_:)),
            name: .yankIgnoreNextChange,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleApplicationActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        resetFrontmostWindow()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func handleApplicationActivated(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication,
              let bundleID = application.bundleIdentifier else {
            return
        }
        lastActivatedBundleID = bundleID
        recentFrontmostBundleIDs.insert(bundleID)
    }

    /// Reset the activation window when watching starts or resumes because the observer also runs while paused.
    private func resetFrontmostWindow() {
        lastActivatedBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        recentFrontmostBundleIDs = lastActivatedBundleID.map { [$0] } ?? []
    }

    @objc private func handleIgnoreNextChange(_ notification: Notification) {
        guard let receipt = notification.object as? PasteboardWriteReceipt,
              receipt.pasteboardName == pasteboardName.rawValue else {
            return
        }
        changeSuppression.register(receipt.generation)
    }

    func startWatching() {
        wantsWatching = true
        resetFrontmostWindow()
        installTimerIfNeeded()
    }

    private func installTimerIfNeeded() {
        guard wantsWatching, !isPaused, timer == nil else { return }

        let pollInterval = Self.pollInterval
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkClipboard()
            }
        }
        // Timer tolerance lets the system coalesce wakeups.
        timer.tolerance = pollInterval / 5
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopWatching() {
        wantsWatching = false
        eligibleText = nil
        invalidateTimer()
        captureQueue.cancelAll()
        store.cancelClipSourceLookups()
    }

    private func invalidateTimer() {
        timer?.invalidate()
        timer = nil
    }

    func pause() {
        isPaused = true
        eligibleText = nil
        invalidateTimer()
        captureQueue.cancelAll()
        store.cancelClipSourceLookups()
    }

    func resume() {
        isPaused = false
        lastChangeCount = pasteboard.changeCount
        resetFrontmostWindow()
        installTimerIfNeeded()
    }

    /// Waits for queued captures to finish updating the history.
    func waitForCaptureQueueIdle() async {
        await captureQueue.waitUntilIdle()
    }

    func checkClipboard() {
        guard !isPaused else { return }

        // The window covers the time since the previous poll, so it restarts on every poll, even
        // one that sees no change or returns early below. A skipped copy then cannot affect the next.
        let windowBundleIDs = recentFrontmostBundleIDs
        recentFrontmostBundleIDs = lastActivatedBundleID.map { [$0] } ?? []

        let currentChangeCount = pasteboard.changeCount

        guard currentChangeCount != lastChangeCount else { return }
        lastChangeCount = currentChangeCount
        eligibleText = nil
        scheduleAutoClear(for: currentChangeCount)

        // App-owned writes tag the exact generation they create, so suppression can't swallow a
        // newer user copy the watcher missed polling for.
        if changeSuppression.shouldSuppress(currentChangeCount) { return }

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let observedAppName = frontmostApp?.localizedName
        let observedBundleID = frontmostApp?.bundleIdentifier
        // AppKit exposes no authenticated pasteboard writer; the observed app is a best-effort
        // display/privacy hint, not a trusted source identity.

        let settings = captureSettings
        let policy = CapturePolicy(excludedBundleIDs: settings.excludedBundleIDs)
        var candidateBundleIDs = windowBundleIDs
        if let observedBundleID { candidateBundleIDs.insert(observedBundleID) }
        if let excludedBundleID = policy.excludedBundleID(among: candidateBundleIDs) {
            Log.capture.info(
                "Skipping copy made while an excluded app was in front: \(excludedBundleID, privacy: .public)"
            )
            return
        }

        // A foreground switch between polls makes the document attribution ambiguous.
        let sourcePID = candidateBundleIDs.count == 1 && observedBundleID != nil
            ? frontmostApp?.processIdentifier : nil
        let codeSourceBundleID = sourcePID == nil ? nil : observedBundleID
        let sourceRequest = self.pasteboardName == .general ? store.makeClipSourceRequest(pid: sourcePID) : nil
        let pasteboardName = self.pasteboardName.rawValue
        let observedAt = Date()
        captureQueue.enqueue(
            loader: {
                guard !Task.isCancelled,
                      let snapshot = PasteboardPayloadMaterializer.materialize(
                          pasteboardName: pasteboardName,
                          expectedGeneration: currentChangeCount,
                          excludedSourceBundleIDs: settings.excludedBundleIDs,
                          keepConcealed: settings.privateClipLifetime != nil
                      ),
                      !Task.isCancelled else {
                    return nil
                }
                let expiration = settings.privateClipLifetime.flatMap { lifetime -> ClipExpiration? in
                    if !snapshot.isConcealed {
                        guard case let .text(text, _) = snapshot.payload,
                              ContentClassifier.isOneTimeCode(text, sourceBundleID: codeSourceBundleID) else { return nil }
                    }
                    return ClipExpiration(beginsAt: observedAt, lifetime: lifetime)
                }
                let capture = Self.prepareCapture(
                    snapshot,
                    isExpiring: expiration != nil,
                    context: ClipboardCaptureContext(
                        sourceApp: observedAppName,
                        observedBundleID: observedBundleID,
                        observedAt: observedAt,
                        settings: settings
                    )
                )
                return PreparedClipboardChange(
                    capture: capture,
                    expiration: expiration,
                    receipt: PasteboardWriteReceipt(pasteboardName: pasteboardName, generation: currentChangeCount),
                    expiringPayload: expiration == nil ? nil : snapshot.payload
                )
            },
            apply: { [weak self] change in
                guard let self else { return }
                if change.expiration == nil,
                   case .text(_, let text, _, _, _, let generation, _) = change.capture,
                   !isPaused, captureSettings.excludedBundleIDs == settings.excludedBundleIDs,
                   generation == pasteboard.changeCount {
                    eligibleText = (generation, text)
                }
                await self.apply(change, sourceRequest: sourceRequest)
            }
        )
    }
}

extension ClipboardWatcher {
    /// The dropped files that can become clips: file URLs with a path short enough to keep. None when the drop
    /// holds too many.
    nonisolated static func droppableFiles(_ urls: [URL]) -> [URL] {
        guard urls.count <= CapturePolicy.maxFileListEntries else { return [] }
        return urls.filter { $0.isFileURL && $0.standardizedFileURL.path.utf8.count <= CapturePolicy.maxFilePathLength }
    }

    /// Saves one clip per file dropped on the menu bar icon: an image file becomes an image clip, any other
    /// file a text clip of its path. Returns whether anything was saved.
    func captureDroppedFiles(_ urls: [URL]) async -> Bool {
        guard !isPaused else { return false }
        var savedAny = false
        for url in Self.droppableFiles(urls) {
            let path = url.standardizedFileURL.path
            let saved: Bool
            if Self.isImageFile(path),
               let capture = await Task.detached(priority: .userInitiated, operation: { Self.imageFileCapture(path) }).value {
                saved = await store.addCaptured(
                    ClipboardItem(type: .image), primaryBlob: .image(capture.pngData), richArchive: nil
                )
            } else {
                saved = store.add(ClipboardItem.text(path))
            }
            savedAny = savedAny || saved
        }
        return savedAny
    }
}

private extension ClipboardWatcher {
    private nonisolated static func prepareCapture(
        _ snapshot: PasteboardPayloadSnapshot,
        isExpiring: Bool,
        context: ClipboardCaptureContext
    ) -> PreparedClipboardCapture {
        switch snapshot.payload {
        case .filePaths(let rawFilePaths):
            return prepareFileCapture(rawFilePaths, context: context)

        case .text(let text, let archive):
            return prepareTextCapture(
                text,
                snapshotGeneration: snapshot.generation,
                richArchive: archive,
                isExpiring: isExpiring,
                context: context
            )

        case .image(let imageData, let archive):
            return prepareImageCapture(
                imageData,
                richArchive: archive,
                context: context
            )

        case .unsupported:
            return .unsupported
        }
    }

    private nonisolated static func prepareFileCapture(
        _ rawFilePaths: [String],
        context: ClipboardCaptureContext
    ) -> PreparedClipboardCapture {
        let policy = CapturePolicy(excludedBundleIDs: context.settings.excludedBundleIDs)
        let filePaths: [String]
        switch policy.decideFileListCapture(
            frontmostBundleID: context.observedBundleID,
            filePaths: rawFilePaths
        ) {
        case .capture(let normalizedPaths):
            filePaths = normalizedPaths
        case .skipEmpty:
            return .unsupported
        case .skipUntrustedSource(let bundleID):
            Log.capture.info(
                "Skipping file-list pasteboard from untrusted observed app: \(bundleID ?? "unknown")"
            )
            return .unsupported
        case .skipInvalidPaths:
            Log.capture.info("Skipping invalid file-list pasteboard")
            return .unsupported
        }

        if filePaths.count == 1,
           let filePath = filePaths.first,
           isImageFile(filePath) {
            guard let capture = imageFileCapture(filePath) else { return .unsupported }
            return .image(
                capture.pngData,
                fingerprint: .image(capture.pngData),
                richArchive: nil,
                sourceApp: context.sourceApp,
                observedAt: context.observedAt
            )
        }
        let summary = filePaths.joined(separator: "\n")
        return .fileText(
            summary,
            fingerprint: .fileList(summary),
            sourceApp: context.sourceApp,
            observedAt: context.observedAt
        )
    }

    private nonisolated static func prepareTextCapture(
        _ text: String,
        snapshotGeneration: Int,
        richArchive: PasteboardArchive?,
        isExpiring: Bool,
        context: ClipboardCaptureContext
    ) -> PreparedClipboardCapture {
        guard isExpiring || CapturePolicy.meetsMinimumLength(
            text,
            minLength: context.settings.minCaptureLength
        ) else {
            return .unsupported
        }
        return .text(
            TextCapturePlan.make(for: text),
            originalText: text,
            fingerprint: .text(text),
            richArchive: richArchive,
            sourceApp: context.sourceApp,
            generation: snapshotGeneration,
            observedAt: context.observedAt
        )
    }

    private nonisolated static func prepareImageCapture(
        _ imageData: Data,
        richArchive: PasteboardArchive?,
        context: ClipboardCaptureContext
    ) -> PreparedClipboardCapture {
        guard case .image(let pngData, let retainedArchive) = normalizedImagePayload(
            from: imageData,
            richArchive: richArchive,
            limits: .capture,
            maxRasterPixels: maxRasterPixels,
            sourceDescription: "pasteboard image"
        ) else {
            return .unsupported
        }
        return .image(
            pngData,
            fingerprint: .image(pngData),
            richArchive: retainedArchive,
            sourceApp: context.sourceApp,
            observedAt: context.observedAt
        )
    }

    private func apply(_ change: PreparedClipboardChange, sourceRequest: ClipSourceRequest?) async {
        guard !Task.isCancelled else { return }
        if let expiration = change.expiration, let payload = change.expiringPayload {
            guard captureSettings.privateClipLifetime != nil else { return }
            applyExpiring(change.capture, expiration: expiration, receipt: change.receipt, payload: payload)
            return
        }

        let resetRevision = store.captureResetRevision

        switch change.capture {
        case .fileText(let summary, let fingerprint, let sourceApp, let observedAt):
            guard !isRepeat(
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision,
                usesWindow: false
            ) else { return }
            let saved = store.add(
                ClipboardItem.text(summary, sourceApp: sourceApp),
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
            recordApplied(
                saved,
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision
            )

        case .text(
            let plan,
            _,
            let fingerprint,
            let archive,
            let sourceApp,
            _,
            let observedAt
        ):
            var isPlainInline = false
            if case .inline = plan.storage { isPlainInline = archive == nil }
            guard !isRepeat(
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision,
                usesWindow: isPlainInline
            ) else { return }
            let saved = await applyTextCapture(
                plan,
                richArchive: archive,
                sourceApp: sourceApp,
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
            recordApplied(
                saved,
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision
            )
            if saved, archive == nil, case .inline(let content) = plan.storage {
                replaceWithCleanLink(content, receipt: change.receipt)
            }

        case .image(let pngData, let fingerprint, let archive, let sourceApp, let observedAt):
            guard !isRepeat(
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision,
                usesWindow: false
            ) else { return }
            var item = ClipboardItem(type: .image, sourceApp: sourceApp)
            item.hasRichContent = archive != nil
            let saved = await store.addCaptured(
                item,
                primaryBlob: .image(pngData),
                richArchive: archive,
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
            recordApplied(
                saved,
                fingerprint,
                sourceApp: sourceApp,
                observedAt: observedAt,
                resetRevision: resetRevision
            )

        case .unsupported:
            break
        }
    }

    private func applyExpiring(
        _ capture: PreparedClipboardCapture, expiration: ClipExpiration, receipt: PasteboardWriteReceipt,
        payload: PasteboardPayload
    ) {
        let item: ClipboardItem
        let image: Data?
        let archive: PasteboardArchive?
        switch capture {
        case let .fileText(text, _, app, _):
            item = .text(text, sourceApp: app)
            image = nil
            archive = nil
        case let .text(_, text, _, rich, app, _, _):
            item = .text(text, sourceApp: app)
            image = nil
            archive = rich
        case let .image(data, _, rich, app, _):
            item = ClipboardItem(type: .image, sourceApp: app)
            image = data
            archive = rich
        case .unsupported:
            return
        }
        store.addExpiring(item, expiration: expiration, receipt: receipt, image: image, archive: archive, payload: payload)
    }

    private func isRepeat(
        _ fingerprint: ClipboardContentFingerprint,
        sourceApp: String?,
        observedAt: Date,
        resetRevision: Int,
        usesWindow: Bool
    ) -> Bool {
        repeatGuard.isRepeat(
            fingerprint,
            sourceApp: sourceApp,
            observedAt: observedAt,
            resetRevision: resetRevision,
            usesWindow: usesWindow
        )
    }

    /// Clears the system clipboard once the chosen time has passed, unless something else was copied since.
    private func scheduleAutoClear(for generation: Int) {
        autoClearTask?.cancel()
        autoClearTask = nil
        let seconds = captureSettings.autoClearSeconds
        guard seconds > 0 else { return }
        autoClearTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.clearClipboard(ifStill: generation)
        }
    }

    private func clearClipboard(ifStill generation: Int) {
        let board = pasteboard
        guard board.changeCount == generation else { return }
        board.clearContents()
        changeSuppression.register(board.changeCount)
    }

    /// Puts the link without tracking on the clipboard. The clip in history keeps the address as it was copied.
    private func replaceWithCleanLink(_ text: String, receipt: PasteboardWriteReceipt) {
        guard captureSettings.cleanLinks, let clean = LinkCleaner.cleaned(text),
              receipt.isCurrent(on: pasteboard) else { return }
        guard let written = PasteController.copyTextToClipboard(clean, pasteboard: pasteboard) else { return }
        scheduleAutoClear(for: written.generation)
    }

    /// A capture that was not saved leaves nothing to suppress, so a retry is never dropped.
    private func recordApplied(
        _ saved: Bool,
        _ fingerprint: ClipboardContentFingerprint,
        sourceApp: String?,
        observedAt: Date,
        resetRevision: Int
    ) {
        guard saved else { return }
        repeatGuard.recordApplied(
            fingerprint,
            sourceApp: sourceApp,
            observedAt: observedAt,
            resetRevision: resetRevision
        )
    }

    private func applyTextCapture(
        _ plan: TextCapturePlan,
        richArchive: PasteboardArchive?,
        sourceApp: String?,
        observedAt: Date,
        sourceRequest: ClipSourceRequest?
    ) async -> Bool {
        let isRich = richArchive != nil
        switch plan.storage {
        case .inline(let content):
            var item = ClipboardItem.text(content, sourceApp: sourceApp)
            item.hasRichContent = isRich
            return await store.addCaptured(
                item,
                primaryBlob: nil,
                richArchive: richArchive,
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
        case .fileBacked(let preview, let fullText, let originalSizeBytes, let searchIndex):
            var item = ClipboardItem(
                type: .text,
                sourceApp: sourceApp,
                textContent: preview,
                originalSizeBytes: originalSizeBytes,
                searchIndex: searchIndex
            )
            item.hasRichContent = isRich
            return await store.addCaptured(
                item,
                primaryBlob: .text(fullText),
                richArchive: richArchive,
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
        case .truncated(let preview, let originalSizeBytes):
            var item = ClipboardItem.truncatedText(
                preview: preview,
                originalSizeBytes: originalSizeBytes,
                sourceApp: sourceApp
            )
            item.hasRichContent = isRich
            return await store.addCaptured(
                item,
                primaryBlob: nil,
                richArchive: richArchive,
                observedAt: observedAt,
                sourceRequest: sourceRequest
            )
        }
    }
}
