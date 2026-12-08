// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit

/// Dictation by holding the Yank key: listens while the key is down, then types the cleaned-up text where the
/// cursor is. Every dictation is also kept as a plain text clip, and the last one can be pasted again.
@MainActor
final class Dictation {
    static let source = "Dictation"
    private static let escapeKeyCode: UInt16 = 53
    /// Shorter than this is a slip of the key, not speech.
    private static let minimumSamples = Int(AudioCapture.sampleRate * 0.4)

    private let settings: SettingsManager
    private let models: SpeechModelStore
    private let clips: ClipboardStore
    private let axPermission: AccessibilityPermission
    private let engine = SpeechEngine()
    private let capture = AudioCapture()
    private let hud = DictationHUD()
    private var listening = false
    private var starting = false
    private var escape: Any?
    private var target: NSRunningApplication?
    private var lastText: String?

    init(settings: SettingsManager, models: SpeechModelStore, clips: ClipboardStore,
         axPermission: AccessibilityPermission) {
        self.settings = settings
        self.models = models
        self.clips = clips
        self.axPermission = axPermission
    }

    /// Starts listening, or writes what was said when it is already listening.
    func toggle() {
        if listening {
            finish()
        } else {
            Task { await begin() }
        }
    }

    /// Whether holding the Yank key dictates: the setting is on and the chosen model is on this Mac.
    var holdsToDictate: Bool {
        settings.dictateOnHold && models.fileURL(of: settings.speechModel) != nil
    }

    /// The key went down and has been held long enough.
    func begin() async {
        guard !listening, !starting else { return }
        starting = true
        defer { starting = false }
        guard await AudioCapture.requestAccess() else {
            hud.show(.message("Allow the microphone for Yank in System Settings"))
            return
        }
        target = NSWorkspace.shared.frontmostApplication
        do {
            let hud = hud
            try capture.start { level in
                Task { @MainActor in hud.push(level: level) }
            }
        } catch {
            hud.show(.message("Could not listen to the microphone"))
            return
        }
        listening = true
        hud.show(.listening)
        watchEscape()
    }

    /// The key came up: write what was said.
    func finish() {
        guard listening else { return }
        let heard = stopListening()
        guard heard.count >= Self.minimumSamples, let file = models.fileURL(of: settings.speechModel) else {
            hud.hide()
            return
        }
        hud.show(.writing)
        let vocabulary = settings.speechVocabulary.map(\.term)
        let style = settings.writingStyle(forApp: target?.bundleIdentifier)
        let replacements = settings.wordReplacements
        Task { [weak self, engine = self.engine] in
            do {
                let raw = try await engine.transcribe(heard, modelFile: file, vocabulary: vocabulary)
                let text = DictationCleanup.clean(raw, style: style, replacements: replacements)
                self?.insert(text)
            } catch {
                self?.hud.show(.message("Could not write that down"))
            }
        }
    }

    func cancel() {
        guard listening else { return }
        _ = stopListening()
        hud.hide()
    }

    /// Types the last dictation again.
    func pasteLast() {
        guard let lastText else {
            hud.show(.message("Nothing dictated yet"))
            return
        }
        PasteController.pasteText(lastText, axPermission: axPermission)
    }

    private func insert(_ text: String) {
        guard !text.allSatisfy(\.isWhitespace) else {
            hud.show(.message("Nothing heard"))
            return
        }
        hud.hide()
        lastText = text
        clips.add(ClipboardItem.text(text, sourceApp: Self.source))
        PasteController.pasteText(text, axPermission: axPermission, previousApp: target)
    }

    private func stopListening() -> [Float] {
        listening = false
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        return capture.stop()
    }

    private func watchEscape() {
        escape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Self.escapeKeyCode else { return }
            Task { @MainActor in self?.cancel() }
        }
    }
}
