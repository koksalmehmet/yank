// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

/// Runs the commands that have no screen of their own: from the launcher, and from the keys in `CommandKeys`.
@MainActor
final class FeatureCommands {
    private static let emptyLaterSeconds = 60
    private static let sourceName = "Yank – Capture"
    /// The launcher is still closing when its command runs; the capture overlay waits until it is gone.
    private static let launcherCloseDelay = Duration.milliseconds(250)

    private let store: ClipboardStore
    private let axPermission: AccessibilityPermission
    let keepAwakeForAgents: KeepAwakeForAgents
    private let handOff: HandOffToAgent
    private let save: SaveCommand?
    private let dictation: Dictation
    private let speech: ReadAloud
    private let commandPicker = AwakeCommandPickerPresenter()
    private let showLauncher: @MainActor () -> Void
    private let hud = YankActionHUD()
    private let screenText = LauncherScreenText()
    private var emptyLaterTask: Task<Void, Never>?

    init(store: ClipboardStore, axPermission: AccessibilityPermission, keepAwakeForAgents: KeepAwakeForAgents,
         handOff: HandOffToAgent, save: SaveCommand?, dictation: Dictation, speech: ReadAloud,
         showLauncher: @escaping @MainActor () -> Void) {
        self.store = store
        self.axPermission = axPermission
        self.keepAwakeForAgents = keepAwakeForAgents
        self.handOff = handOff
        self.save = save
        self.dictation = dictation
        self.speech = speech
        self.showLauncher = showLauncher
    }

    func run(_ command: YankCommandID) {
        switch command {
        case .pastePlainText: pastePlainText()
        case .cleanLink: cleanLink()
        case .emptyClipboardLater: emptyClipboardLater()
        case .captureArea: capture(.picture)
        case .readQR: capture(.qrCode)
        case .restoreWindow: restoreWindow()
        case .keepAwakeForAgents: keepAwakeForAgents.toggle()
        case .keepAwakeUntilCommandEnds: pickCommandToWaitFor()
        case .handOffToAgent: Task { await handOff.run() }
        case .save: save?.run()
        case .dictate: dictation.toggle()
        case .pasteLastDictation: dictation.pasteLast()
        case .readAloud: readAloud()
        case .pasteSeveral: pasteSeveral()
        default: break
        }
    }

    /// A key from `CommandKeys`, which names a command id or a window layout.
    func run(key name: String) {
        if name.hasPrefix(CommandKeys.windowPrefix),
           let placement = LauncherWindowPlacement(rawValue: String(name.dropFirst(CommandKeys.windowPrefix.count))) {
            _ = LauncherWindows.run(placement.rawValue, action: .run, for: NSWorkspace.shared.frontmostApplication)
        } else if let command = YankCommandID(rawValue: name) {
            run(command)
        }
    }

    private func say(_ message: String) {
        hud.show(.init(message: message), on: nil)
    }

    private func clipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// Reads the selected text aloud, or the clipboard when nothing is selected. Again stops it.
    private func readAloud() {
        if speech.state == .speaking {
            speech.stop()
            return
        }
        let selected = SelectionReader.read(in: NSWorkspace.shared.frontmostApplication,
                                            excluding: SettingsManager.shared.excludedBundleIDs)?.text
        guard let text = selected ?? clipboardText(), !text.allSatisfy(\.isWhitespace) else {
            say("Nothing to read")
            return
        }
        speech.play(ReaderText(text).sentences, from: 0)
    }

    private func pickCommandToWaitFor() {
        commandPicker.show { [keepAwakeForAgents = self.keepAwakeForAgents] entry in
            keepAwakeForAgents.keepAwake(untilEnds: entry.pid, named: entry.name)
        }
    }

    /// Opens the launcher on the history. Clips are picked there with ⌘-click, ⇧-click or ⇧ with the arrow keys,
    /// and Return pastes them in order, one per line.
    private func pasteSeveral() {
        Task { [weak self] in
            do { try await Task.sleep(for: Self.launcherCloseDelay) } catch { return }
            self?.showLauncher()
        }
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

    private func restoreWindow() {
        if !LauncherWindows.restore(for: NSWorkspace.shared.frontmostApplication) { say("No window to restore") }
    }

    private func capture(_ mode: LauncherScreenText.Mode) {
        Task { [weak self] in
            do { try await Task.sleep(for: Self.launcherCloseDelay) } catch { return }
            self?.screenText.start(mode: mode) { [weak self] outcome in self?.finishCapture(outcome) }
        }
    }

    private func finishCapture(_ outcome: LauncherScreenText.Outcome) {
        switch outcome {
        case let .copied(text, _):
            guard PasteController.copyTextToClipboard(text) != nil, store.add(.text(text, sourceApp: Self.sourceName)) else {
                say("Could not save the code")
                return
            }
            say("Code copied")
        case let .picture(png, _):
            Task { await keepPicture(png) }
        case .noCode:
            say("No QR code found")
        case .noText:
            say("No text found")
        case .permissionNeeded:
            say("Allow Screen Recording in System Settings to capture")
        case .failed:
            say("Could not capture the screen")
        case .cancelled:
            break
        }
    }

    private func keepPicture(_ png: Data) async {
        let board = NSPasteboard.general
        guard PasteController.performPasteboardWrite(to: board, { board.setData(png, forType: .png) }) != nil,
              await store.addCaptured(
                ClipboardItem(type: .image, sourceApp: Self.sourceName), primaryBlob: .image(png), richArchive: nil
              ) else {
            say("Could not save the picture")
            return
        }
        say("Picture copied")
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
