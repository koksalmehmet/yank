// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

/// Runs the commands that have no screen of their own: from the launcher, and from the keys in `CommandKeys`.
@MainActor
final class FeatureCommands {
    private static let emptyLaterSeconds = 60

    private let settings: SettingsManager
    private let axPermission: AccessibilityPermission
    private let hud = YankActionHUD()
    private var emptyLaterTask: Task<Void, Never>?

    init(settings: SettingsManager, axPermission: AccessibilityPermission) {
        self.settings = settings
        self.axPermission = axPermission
    }

    func run(_ command: YankCommandID) {
        switch command {
        case .pastePlainText: pastePlainText()
        case .cleanLink: cleanLink()
        case .emptyClipboardLater: emptyClipboardLater()
        default: break
        }
    }

    /// A key from `CommandKeys`: a command id, or a window layout.
    func run(key name: String) {
        if let command = YankCommandID(rawValue: name) { run(command) }
    }

    private func say(_ message: String) {
        hud.show(.init(message: message), on: nil)
    }

    private func clipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    private func pastePlainText() {
        guard let text = clipboardText(), !text.isEmpty else {
            say("Nothing to paste")
            return
        }
        PasteController.pasteText(text, axPermission: axPermission)
    }

    private func cleanLink() {
        guard let text = clipboardText(), let clean = LinkCleaner.cleaned(text) else {
            say("Nothing to clean")
            return
        }
        guard PasteController.copyTextToClipboard(clean) != nil else {
            say("Could not clean the link")
            return
        }
        say("Link cleaned")
    }

    private func emptyClipboardLater() {
        emptyLaterTask?.cancel()
        let board = NSPasteboard.general
        let generation = board.changeCount
        say("The clipboard will empty in 1 minute")
        emptyLaterTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.emptyLaterSeconds)) } catch { return }
            guard board.changeCount == generation else { return }
            PasteController.performPasteboardWrite(to: board) { true }
            self?.emptyLaterTask = nil
        }
    }
}
