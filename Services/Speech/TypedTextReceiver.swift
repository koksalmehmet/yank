// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Types what a phone sent from its microphone (a `typed-text` notice addressed to this Mac) where the cursor is.
/// It does so only while "Let my phones type here" is on, and deletes the notice at once.
@MainActor
final class TypedTextReceiver {
    private let settings: SettingsManager
    private let axPermission: AccessibilityPermission
    private let notices: () -> NoticeStore?
    private let account: () -> ServerSyncController?
    private var handled: Set<UUID> = []
    private var observer: NSObjectProtocol?

    init(settings: SettingsManager, axPermission: AccessibilityPermission, notices: @escaping () -> NoticeStore?,
         account: @escaping () -> ServerSyncController?) {
        self.settings = settings
        self.axPermission = axPermission
        self.notices = notices
        self.account = account
        observer = NotificationCenter.default.addObserver(forName: .yankNoticesReplaced, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.typeWaitingText() }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func typeWaitingText() {
        guard settings.phonesMayType, let store = notices(), let device = account()?.deviceIDHex else { return }
        let now = Date()
        for entry in store.noticesForSync {
            guard case let .live(notice) = entry, notice.kind == .typedText, notice.to == device,
                  !notice.isExpired(at: now), !handled.contains(notice.id),
                  let text = notice.text, !text.isEmpty else { continue }
            handled.insert(notice.id)
            do {
                try store.delete(id: notice.id, now: now)
            } catch {
                Log.app.warning("Could not delete text a phone typed here.")
            }
            PasteController.pasteText(text, axPermission: axPermission)
        }
    }
}
