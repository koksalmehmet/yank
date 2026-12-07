// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

@MainActor
enum ClipShareAction {
    static func share(_ clip: ClipboardItem, store: ClipboardStore,
                      account: ServerSyncController?) async -> (copied: Bool, message: String) {
        guard let auth = AppLockController.shared.authorizePaste() else {
            return (false, ClipShareSealer.lockedFailureMessage)
        }
        let isAuthorized: @MainActor () -> Bool = { auth.isValid }
        guard let account, account.canShare(clip) else {
            return (false, ClipShareSealer.genericFailureMessage)
        }
        guard let sharePayload = await payload(for: clip, store: store) else {
            return (false, clip.type == .image ? "Could not load the clip’s image" : "Could not load the clip’s text")
        }
        guard isAuthorized() else {
            return (false, ClipShareSealer.lockedFailureMessage)
        }
        switch await ClipShareSealer.createLink(
            payload: sharePayload,
            account: account,
            shouldContinue: isAuthorized
        ) {
        case .success(let created):
            guard isAuthorized() else {
                await account.deleteShare(id: created.id)
                return (false, ClipShareSealer.lockedFailureMessage)
            }
            guard PasteController.copyTextToClipboard(created.url) != nil else {
                await account.deleteShare(id: created.id)
                return (false, "Could not copy the link")
            }
            return (true, "Link copied")
        case .failure(let error):
            return (false, error.message)
        }
    }

    private static func payload(for clip: ClipboardItem, store: ClipboardStore) async -> ClipSharePayload? {
        switch clip.type {
        case .text:
            guard let text = await store.pasteAsTextContent(for: clip), !text.isEmpty else { return nil }
            return .text(text)
        case .image:
            guard let image = await store.imagePNGDataAsync(for: clip), !image.isEmpty else { return nil }
            return .imagePNG(image)
        }
    }
}
