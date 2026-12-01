// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

@MainActor
enum ClipPhoneAction {
    static let title = "Send to iPhone"

    static func title(for phone: SyncDeviceRecord) -> String {
        "Send to \(phone.name.value)"
    }

    static func send(_ clip: ClipboardItem, to target: Data, store: ClipboardStore, account: ServerSyncController?)
        async -> (sent: Bool, message: String) {
        guard let auth = AppLockController.shared.authorizePaste() else {
            return (false, "Unlock Yank to send clips.")
        }
        guard let account else { return (false, "This phone can’t receive clips from Yank right now.") }
        guard let phone = account.phoneTargets(for: clip).first(where: { $0.id == target }) else {
            return (false, "This phone can’t receive clips from Yank right now.")
        }
        guard let text = await store.pasteAsTextContent(for: clip), !text.isEmpty else {
            return (false, "Could not load the clip’s text")
        }
        guard !Task.isCancelled else { return (false, "Sending was interrupted.") }
        guard auth.isValid else { return (false, "Unlock Yank to send clips.") }
        guard !account.isBusy else { return (false, "Sync is busy. Try again.") }
        if await account.sendToPhone(text, clipID: clip.id, to: target) {
            return (true, "Sent to \(phone.name.value)")
        }
        return (false, account.actionError ?? "Yank couldn’t send this clip. Try again.")
    }
}
