// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import Foundation

/// Types what a phone sent from its microphone (a `typed-text` notice addressed to this Mac) where the cursor is.
/// It does so only while "Let my phones type here" is on, and deletes the notice at once.
@MainActor
final class TypedTextReceiver {
    /// A notice dated further ahead than this was written on a clock that is wrong.
    private static let clockSkew: TimeInterval = 30
    /// How long the pasted text stays on the clipboard before the person's own contents return.
    private static let restoreDelay: Duration = .milliseconds(500)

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
        guard let store = notices(), let device = account()?.deviceIDHex else { return }
        let now = Date()
        for entry in store.noticesForSync {
            guard case let .live(notice) = entry, notice.kind == .typedText, notice.to == device,
                  !handled.contains(notice.id) else { continue }
            handled.insert(notice.id)
            // Text this Mac will not type must not stay on its disk, so the notice goes either way.
            let text = settings.phonesMayType ? typableText(of: notice, at: now) : nil
            do {
                try store.delete(id: notice.id, now: now)
            } catch {
                Log.app.warning("Could not delete text a phone typed here.")
                continue
            }
            if let text { paste(text) }
        }
    }

    /// The text to type for a notice that is fresh, lasts no longer than the rule allows, and arrives while no
    /// password field has the keyboard.
    private func typableText(of notice: Notice, at now: Date) -> String? {
        guard !notice.isExpired(at: now),
              notice.createdAt <= now.addingTimeInterval(Self.clockSkew),
              now.timeIntervalSince(notice.createdAt) <= Notice.typedTextLifetime,
              notice.expires <= notice.createdAt.addingTimeInterval(Notice.typedTextLifetime),
              !IsSecureEventInputEnabled(), let text = notice.text else { return nil }
        let typed = Self.withoutControlCharacters(text)
        return typed.isEmpty ? nil : typed
    }

    /// Keeps tabs and line breaks and drops every other control character, so a terminal cannot be told to run
    /// something by a stray escape or carriage return.
    private static func withoutControlCharacters(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
        return String(String.UnicodeScalarView(lines.unicodeScalars.filter { scalar in
            scalar == "\t" || scalar == "\n" || !CharacterSet.controlCharacters.contains(scalar)
        }))
    }

    /// Pastes the text and, once the paste has gone, puts back what the person had on the clipboard.
    private func paste(_ text: String) {
        let pasteboard = NSPasteboard.general
        let before = PasteController.snapshotContents(of: pasteboard, generation: pasteboard.changeCount)
        PasteController.pasteText(text, axPermission: axPermission, onSuccess: { [weak self] in
            // Without Accessibility permission the text stays on the clipboard for the person to paste by hand.
            guard let self, axPermission.isTrusted, let before else { return }
            restore(before, on: pasteboard)
        })
    }

    private func restore(_ items: [NSPasteboardItem], on pasteboard: NSPasteboard) {
        let written = pasteboard.changeCount
        Task { @MainActor in
            do { try await Task.sleep(for: Self.restoreDelay) } catch { return }
            guard pasteboard.changeCount == written else { return }
            guard let copies = PasteController.copyPasteboardItems(items),
                  PasteController.performPasteboardWrite(to: pasteboard, { copies.isEmpty || pasteboard.writeObjects(copies) }) != nil
            else {
                Log.paste.error("Could not put the clipboard back after typing a phone's text")
                return
            }
        }
    }
}
