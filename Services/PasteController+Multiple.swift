// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa

@MainActor
extension PasteController {
    private static let multiplePasteFocusDelay: Duration = .milliseconds(100)
    private static let multiplePasteInterval: Duration = .milliseconds(500)

    private struct PasteBatch {
        let content: PreparedMultipleContent
        var smartMessage: String? = nil
        var retainedImages: [URL] = []

        var imageURLs: [URL] { content.imageURLs + retainedImages }
    }

    static func pasteMultiple(
        _ items: [ClipboardItem],
        store: ClipboardStore,
        axPermission: AccessibilityPermission? = nil,
        previousApp: NSRunningApplication? = nil,
        aroundDispatch: DispatchGuard? = nil,
        alternatePolicy: CleanPastePolicy? = nil,
        authorization: AppLockController.PasteAuthorization? = nil,
        onCopied: (@MainActor () -> Void)? = nil
    ) {
        let isAuthorized: @MainActor () -> Bool = { AppLockController.shared.isPasteAuthorized(authorization) }
        guard isAuthorized() else { return }
        guard let first = items.first else { return }
        guard items.count > 1 else {
            paste(first, store: store, policy: alternatePolicy ?? CleanPastePolicy(), flipDefault: alternatePolicy != nil,
                  axPermission: axPermission, previousApp: previousApp,
                  aroundDispatch: aroundDispatch, authorization: authorization, onCopied: onCopied)
            return
        }
        let pasteboard = NSPasteboard.general
        let intent = deferredWriteCoordinator.begin(for: pasteboard)
        let target = previousApp ?? NSWorkspace.shared.frontmostApplication
        let destination = alternatePolicy == nil && SettingsManager.shared.smartPaste
            ? smartPasteDestination(for: target) : nil
        Task { @MainActor in
            guard isAuthorized() else { return }
            let batches = await preparePasteBatches(items, store: store, alternatePolicy: alternatePolicy,
                                                   destination: destination)
            guard !batches.isEmpty else { return }
            axPermission?.refresh()
            if let axPermission, !axPermission.isTrusted {
                guard isAuthorized(), items.allSatisfy({ store.canPaste($0) }), deferredWriteCoordinator.claim(intent, for: pasteboard) else {
                    for batch in batches { removeTempFiles(for: batch.imageURLs) }
                    return
                }
                if writeBatchesForManualPaste(batches, to: pasteboard) != nil {
                    store.moveToTop(items)
                    onCopied?()
                    showAccessibilityHUD(axPermission, previousApp: target)
                }
                return
            }

            var batchIntent = intent
            var written = 0
            var dispatched = 0
            defer {
                for batch in batches.dropFirst(written) { removeTempFiles(for: batch.imageURLs) }
                if dispatched == batches.count { store.moveToTop(items) }
            }
            guard isAuthorized(), deferredWriteCoordinator.isPending(intent, for: pasteboard) else { return }
            target?.activate()
            for (index, batch) in batches.enumerated() {
                let wait = index == 0 ? multiplePasteFocusDelay : multiplePasteInterval
                do {
                    try await Task.sleep(for: wait)
                } catch is CancellationError {
                    return
                } catch {
                    Log.paste.error("Could not wait to dispatch multiple clips: \(error.localizedDescription)")
                    return
                }
                guard !Task.isCancelled, isAuthorized(), target == nil || isFrontmostPasteTarget(target),
                      items.allSatisfy({ store.canPaste($0) }),
                      deferredWriteCoordinator.claim(batchIntent, for: pasteboard) else { return }
                let receipt = writePreparedMultipleContents(batch.content, to: pasteboard,
                                                            temporaryFileCleanupDelay: pasteFileCleanupDelay)
                scheduleTempFileCleanup(batch.retainedImages, afterPasteboardWrite: receipt != nil,
                                        delay: pasteFileCleanupDelay)
                written += 1
                guard let receipt else {
                    Log.paste.error("Could not write a selection batch to the pasteboard.")
                    return
                }
                if written == 1 { onCopied?() }
                guard isAuthorized(), receipt.isCurrent(on: pasteboard),
                      dispatchPaste(to: target, around: index == 0 ? aroundDispatch : nil) else { return }
                dispatched += 1
                if let message = batch.smartMessage { showSmartPasteHUD(message) }
                if index + 1 < batches.count { batchIntent = deferredWriteCoordinator.begin(for: pasteboard) }
            }
        }
    }

    private static func preparePasteBatches(
        _ items: [ClipboardItem], store: ClipboardStore, alternatePolicy: CleanPastePolicy?,
        destination: SmartPasteRules.Destination?
    ) async -> [PasteBatch] {
        var groups: [[ClipboardItem]] = []
        for item in items {
            if let last = groups.indices.last, groups[last].first?.type == item.type {
                groups[last].append(item)
            } else {
                groups.append([item])
            }
        }
        var batches: [PasteBatch] = []
        for group in groups {
            let batch: PasteBatch
            if let alternatePolicy, group.first?.type == .text {
                guard let text = await prepareAlternateText(group, store: store, policy: alternatePolicy) else {
                    for batch in batches { removeTempFiles(for: batch.imageURLs) }
                    Log.paste.error("Could not load all selected clips for the alternate paste.")
                    return []
                }
                batch = PasteBatch(content: .init(text: text, imageURLs: []))
            } else if let destination, destination.readsTables, group.first?.type == .text {
                batch = await prepareSmartTextBatch(group, store: store, destination: destination)
            } else {
                let content = await prepareMultipleContents(of: group, store: store)
                if destination == .terminal, content.hasImages {
                    let paths = content.imageURLs.map { SmartPasteRules.terminalPath($0.path) }.joined(separator: "\n")
                    batch = PasteBatch(content: .init(text: paths, imageURLs: []),
                                       smartMessage: SmartPasteRules.Format.imagePath.message,
                                       retainedImages: content.imageURLs)
                } else {
                    batch = PasteBatch(content: content)
                }
            }
            if batch.content.hasText || batch.content.hasImages { batches.append(batch) }
        }
        return batches
    }

    private static func prepareSmartTextBatch(
        _ items: [ClipboardItem], store: ClipboardStore, destination: SmartPasteRules.Destination
    ) async -> PasteBatch {
        var parts: [String] = []
        var formats: Set<SmartPasteRules.Format> = []
        for item in items {
            guard let text = await store.fullTextAsync(for: item) else { continue }
            let archive = await store.richArchiveAsync(for: item)
            let adaptation = await smartPasteText(text, item: item, archive: archive, destination: destination)
            parts.append(adaptation?.text ?? text)
            if let format = adaptation?.format { formats.insert(format) }
        }
        let conversions = formats.subtracting([.plainText])
        let message = conversions.count > 1 ? "Pasted as Markdown links and tables"
            : conversions.first?.message ?? formats.first?.message
        let separator = formats.contains(.markdownTable) ? "\n\n" : "\n"
        return PasteBatch(content: .init(text: parts.joined(separator: separator), imageURLs: []), smartMessage: message)
    }

    private static func prepareAlternateText(
        _ items: [ClipboardItem], store: ClipboardStore, policy: CleanPastePolicy
    ) async -> String? {
        var parts: [String] = []
        for item in items {
            guard let text = await store.pasteAsTextContent(for: item) else { return nil }
            let alternate = policy.cleansByDefault(item) ? text : await cleanText(text)
            parts.append(alternate)
        }
        return parts.joined(separator: "\n")
    }

    private static func writeBatchesForManualPaste(
        _ batches: [PasteBatch], to pasteboard: NSPasteboard
    ) -> PasteboardWriteReceipt? {
        let objects: [NSPasteboardWriting] = batches.flatMap { batch -> [NSPasteboardWriting] in
            if batch.content.hasText { return [batch.content.text as NSString] }
            return batch.content.imageURLs.map { $0 as NSURL }
        }
        let receipt = performPasteboardWrite(to: pasteboard) { pasteboard.writeObjects(objects) }
        scheduleTempFileCleanup(batches.flatMap(\.imageURLs), afterPasteboardWrite: receipt != nil, delay: pasteFileCleanupDelay)
        if receipt == nil { Log.paste.error("Could not write the selected clips to the pasteboard.") }
        return receipt
    }
}
