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
    private static let handledKey = "yank.typedText.handled"
    private var handled = UserDefaults.standard.dictionary(forKey: TypedTextReceiver.handledKey) as? [String: Date] ?? [:]
    private var pending: [UUID: Task<Bool, Never>] = [:]
    private var pasteTail: (id: UUID, task: Task<Bool, Never>)?
    private var clipboardRestore: (items: [NSPasteboardItem], generation: Int)?
    private var readsServer = false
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
        guard !readsServer else { return }
        readsServer = true
        Task { [weak self] in await self?.drainNotices() }
    }

    private func drainNotices() async {
        defer { readsServer = false }
        guard let store = notices(), let device = account()?.deviceIDHex else { return }
        while account()?.deviceIDHex == device,
              let notice = store.noticesForSync.lazy.compactMap({ entry -> Notice? in
                  guard case let .live(notice) = entry, notice.kind == .typedText, notice.to == device else { return nil }
                  return notice
              }).first {
            if let keyID = store.openingKeyID(for: notice) {
                _ = await receive(notice, allowsManualPaste: true, openingKeyID: keyID)
            }
            do {
                try store.delete(id: notice.id, now: .now)
            } catch {
                Log.app.warning("Could not delete text a phone typed here.")
                return
            }
        }
    }

    func receiveLAN(_ notice: Notice, openedWith openingAccount: TypedTextLANAccount) async -> Bool {
        await receive(notice, allowsManualPaste: false, openingKeyID: openingAccount.openingKeyID)
    }

    private func receive(_ notice: Notice, allowsManualPaste: Bool, openingKeyID: Data) async -> Bool {
        let now = Date()
        guard settings.syncRoute == .yourServer, let account = account(), case .active = account.accountStatus,
              let device = account.deviceIDHex,
              let accountID = account.accountIDHex, notice.kind == .typedText, notice.to == device,
              account.isCurrentTypedTextOpeningKey(openingKeyID),
              !notice.isExpired(at: now) else { return false }
        handled = handled.filter { $0.value > now }
        let key = accountID + "/" + notice.id.uuidString
        if handled[key] != nil { return true }
        while let existing = pending[notice.id] {
            if await existing.value { return handled[key] != nil }
            if !allowsManualPaste { return false }
        }
        guard settings.phonesMayType, let text = typableText(of: notice, at: now) else { return false }
        let previous = pasteTail?.task
        let task = Task { @MainActor in
            _ = await previous?.value
            defer {
                pending.removeValue(forKey: notice.id)
                if pasteTail?.id == notice.id { pasteTail = nil }
            }
            guard let current = try? await account.typedTextLANAccount(), current.openingKeyID == openingKeyID
            else { return false }
            let accepted = await paste(text, allowsManualPaste: allowsManualPaste) { [weak self] in
                guard let self, self.settings.syncRoute == .yourServer, self.account() === account,
                      case .active = account.accountStatus, account.accountIDHex == accountID,
                      account.isCurrentTypedTextOpeningKey(openingKeyID),
                      account.deviceIDHex == device else { return false }
                return self.settings.phonesMayType && !notice.isExpired(at: .now) && !IsSecureEventInputEnabled()
                    && AppLockController.shared.isPasteAuthorized(nil)
            }
            if accepted {
                handled[key] = notice.expires
                UserDefaults.standard.set(handled, forKey: Self.handledKey)
            }
            return accepted
        }
        pending[notice.id] = task
        pasteTail = (notice.id, task)
        return await task.value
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

    private func paste(_ text: String, allowsManualPaste: Bool, validate: @escaping @MainActor () -> Bool) async -> Bool {
        guard validate() else { return false }
        axPermission.refresh()
        guard axPermission.isTrusted else {
            if allowsManualPaste, validate() {
                if PasteController.copyTextToClipboard(text) != nil {
                    PasteController.showAccessibilityHUD(axPermission, previousApp: nil)
                } else {
                    Log.paste.error("Could not copy text a phone typed here.")
                }
            }
            return false
        }
        let pasteboard = NSPasteboard.general
        let generation = pasteboard.changeCount
        let before = clipboardRestore?.generation == generation
            ? clipboardRestore?.items : PasteController.snapshotContents(of: pasteboard, generation: generation)
        let result = await PasteController.pasteTextResult(
            text, isAccessibilityTrusted: true, validateTarget: validate,
            focusSettleDelay: .zero, focusSettler: { _ in },
            onWrite: { receipt in
                if let before { self.clipboardRestore = (before, receipt.generation) }
                else { self.clipboardRestore = nil }
            },
            eventDispatcher: { PasteController.dispatchPaste(to: nil, around: nil) }
        )
        if let restoreJob = clipboardRestore, pasteboard.changeCount == restoreJob.generation {
            restore(restoreJob.items, on: pasteboard)
        }
        switch result {
        case .dispatched:
            return true
        case .pasteboardWriteFailed, .syntheticEventFailed:
            Log.paste.error("Could not paste text a phone typed here.")
            return false
        case .cancelled, .missingPayload, .accessibilityUnavailable:
            return false
        }
    }

    private func restore(_ items: [NSPasteboardItem], on pasteboard: NSPasteboard) {
        let written = pasteboard.changeCount
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: Self.restoreDelay) } catch { return }
            guard let self, clipboardRestore?.generation == written else { return }
            clipboardRestore = nil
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
