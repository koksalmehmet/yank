// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

struct ExpiringPasteboardContents {
    let receipt: PasteboardWriteReceipt
    let payload: PasteboardPayload

    static func read(_ receipt: PasteboardWriteReceipt) -> ExpiringPasteboardContents? {
        guard let snapshot = PasteboardPayloadMaterializer.materialize(
            pasteboardName: receipt.pasteboardName, expectedGeneration: receipt.generation, keepConcealed: true
        ), snapshot.payload != .unsupported else { return nil }
        return .init(receipt: receipt, payload: snapshot.payload)
    }

    @MainActor
    func clearIfCurrent() {
        let pasteboard = NSPasteboard(name: .init(receipt.pasteboardName))
        guard receipt.isCurrent(on: pasteboard), Self.read(receipt)?.payload == payload,
              receipt.isCurrent(on: pasteboard) else { return }
        pasteboard.clearContents()
    }
}

struct ExpiringClipboardClip {
    let item: ClipboardItem
    let expiration: ClipExpiration
    let image: Data?
    let archive: PasteboardArchive?
    var pasteboardContents: ExpiringPasteboardContents?
    var temporaryImages: [URL] = []
}

extension ClipboardStore {
    func addExpiring(_ item: ClipboardItem, expiration: ClipExpiration, receipt: PasteboardWriteReceipt,
                     image: Data?, archive: PasteboardArchive?, payload: PasteboardPayload? = nil) {
        let pasteboardContents = payload.map { ExpiringPasteboardContents(receipt: receipt, payload: $0) }
            ?? ExpiringPasteboardContents.read(receipt)
        guard !expiration.hasExpired(at: .now) else {
            pasteboardContents?.clearIfCurrent()
            return
        }
        var item = item
        item.timestamp = expiration.beginsAt
        item.expiration = expiration
        item.hasRichContent = archive != nil
        expiringClips.insert(.init(item: item, expiration: expiration, image: image,
                                   archive: archive, pasteboardContents: pasteboardContents), at: 0)
        expiringClipsDidChange(inserted: item.id)
        Feedback.emit(.capture)
        scheduleExpiringClipSweep()
    }

    func expiringClip(for item: ClipboardItem) -> ExpiringClipboardClip? {
        guard let expiration = item.expiration, !expiration.hasExpired(at: .now),
              pendingDeletion?.items.contains(where: { $0.id == item.id }) != true else { return nil }
        return expiringClips.first { $0.item.id == item.id }
    }

    func trackTemporaryImage(_ url: URL, for item: ClipboardItem) {
        if let index = expiringClips.firstIndex(where: { $0.item.id == item.id }) {
            expiringClips[index].temporaryImages.append(url)
            PasteController.cleanupTempFiles(for: [url])
        } else {
            PasteController.removeTempFiles(for: [url])
        }
    }

    func canPaste(_ item: ClipboardItem) -> Bool {
        item.expiration == nil || expiringClip(for: item) != nil
    }

    func trackPasteboardWrite(for item: ClipboardItem, receipt: PasteboardWriteReceipt) {
        guard item.expiration != nil else { return }
        let contents = ExpiringPasteboardContents.read(receipt)
        if let index = expiringClips.firstIndex(where: { $0.item.id == item.id }) {
            expiringClips[index].pasteboardContents = contents
        } else {
            contents?.clearIfCurrent()
        }
    }

    func discardExpiringClips(among ids: Set<UUID>) {
        removeExpiringClips(among: ids, keeping: false)
    }

    func removeExpiringClips(among ids: Set<UUID>, keeping: Bool) {
        let removed = expiringClips.filter { ids.contains($0.item.id) }
        guard !removed.isEmpty else { return }
        expiringClips.removeAll { ids.contains($0.item.id) }
        if !keeping {
            for entry in removed {
                entry.pasteboardContents?.clearIfCurrent()
                PasteController.removeTempFiles(for: entry.temporaryImages)
            }
        }
        expiringClipsDidChange()
        scheduleExpiringClipSweep()
    }

    private func scheduleExpiringClipSweep() {
        expiringClipSweep?.cancel()
        expiringClipSweep = nil
        guard let deadline = expiringClips.map(\.expiration.endsAt).min() else { return }
        expiringClipSweep = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            } catch is CancellationError {
                return
            } catch {
                Log.store.error("Could not wait for a private clip to expire: \(error.localizedDescription)")
                return
            }
            guard let self, !Task.isCancelled else { return }
            expiringClipSweep = nil
            let now = Date.now
            let expired = Set(expiringClips.filter { $0.expiration.hasExpired(at: now) }.map(\.item.id))
            if expired.isEmpty { scheduleExpiringClipSweep() }
            else { discardExpiringClips(among: expired) }
        }
    }
}
