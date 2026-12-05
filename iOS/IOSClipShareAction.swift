// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum IOSClipShareCopy {
    static func limitLine(for choice: ClipShareChoice) -> String {
        switch choice {
        case .oneView: "Opens once · expires in 30 days"
        case .day: "Expires in 1 day"
        case .week: "Expires in 7 days"
        }
    }
}

@MainActor
enum IOSClipShareAction {
    static func share(
        _ clip: ClipboardItem,
        choice: ClipShareChoice,
        store: ClipStore,
        account: ServerSyncController?
    ) async -> (copied: Bool, message: String) {
        IOSAppLock.shared.checkExpiry()
        guard !IOSAppLock.shared.isLocked else {
            return (false, ClipShareSealer.lockedFailureMessage)
        }
        let generation = IOSAppLock.shared.lockGeneration
        let isAuthorized: @MainActor () -> Bool = {
            IOSAppLock.shared.checkExpiry()
            return !IOSAppLock.shared.isLocked && IOSAppLock.shared.lockGeneration == generation
        }
        guard let account, account.canShare(clip) else {
            return (false, ClipShareSealer.genericFailureMessage)
        }
        guard !clip.isTruncated else {
            return (false, "Preview-only clips can’t be shared by link")
        }
        guard let sharePayload = await payload(for: clip, store: store) else {
            return (false, clip.type == .image ? "Could not load the clip’s image" : "Could not load the clip’s text")
        }
        guard isAuthorized() else {
            return (false, ClipShareSealer.lockedFailureMessage)
        }
        switch await ClipShareSealer.createLink(
            payload: sharePayload,
            choice: choice,
            account: account,
            shouldContinue: isAuthorized
        ) {
        case .success(let created):
            guard isAuthorized() else {
                await account.deleteShare(id: created.id)
                return (false, ClipShareSealer.lockedFailureMessage)
            }
            guard store.copyStringToPasteboard(created.url) else { return (false, "Could not copy the link") }
            return (true, "Copied. \(IOSClipShareCopy.limitLine(for: choice))")
        case .failure(let error):
            return (false, error.message)
        }
    }

    private static func payload(for clip: ClipboardItem, store: ClipStore) async -> ClipSharePayload? {
        switch clip.type {
        case .text:
            guard let text = await store.fullText(for: clip), !text.isEmpty else { return nil }
            return .text(text)
        case .image:
            guard let image = await store.imagePNGData(for: clip), !image.isEmpty else { return nil }
            return .imagePNG(image)
        }
    }
}
