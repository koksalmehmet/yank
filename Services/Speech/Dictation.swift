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
    /// A dictation that runs this long ends by itself, in case the key's release never arrives.
    private static let longestDictation: Duration = .seconds(120)

    private let settings: SettingsManager
    private let speech: SpeechLibrary
    private let clips: ClipboardStore
    private let axPermission: AccessibilityPermission
    private let capture = AudioCapture()
    private let hud = DictationHUD()
    private let modelOffer = YankActionHUD()
    private var listening = false
    private var starting = false
    private var escape: Any?
    private var target: NSRunningApplication?
    private var lastText: String?
    private var limit: Task<Void, Never>?

    init(settings: SettingsManager, speech: SpeechLibrary, clips: ClipboardStore,
         axPermission: AccessibilityPermission) {
        self.settings = settings
        self.speech = speech
        self.clips = clips
        self.axPermission = axPermission
    }

    /// Starts listening, or writes what was said when it is already listening.
    func toggle() {
        if listening {
            finish()
        } else {
            Task { await begin(holding: false) }
        }
    }

    var holdsToDictate: Bool {
        settings.dictateOnHold
    }

    /// The key went down and has been held long enough, or the Dictate command ran (`holding` is false).
    func begin(holding: Bool = true) async {
        guard !listening, !starting else { return }
        starting = true
        defer { starting = false }
        guard speech.isReady else {
            offerModel()
            return
        }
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
        hud.show(.listening(holding: holding))
        watchEscape()
        limit = Task { [weak self] in
            do { try await Task.sleep(for: Self.longestDictation) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    private func offerModel() {
        guard let model = speech.chosen else {
            hud.show(.message(SpeechError.noModel.message))
            return
        }
        switch speech.activity[model.id] {
        case .downloading:
            hud.show(.message("Downloading \(model.name)…"))
        case .failed, nil:
            let size = ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file)
            let action = YankActionHUD.Feedback.Action(title: "Download \(size)", run: { [speech] in speech.download(model) })
            modelOffer.show(.init(message: "Dictation needs \(model.name)", action: action), on: nil)
        }
    }

    /// The key came up: write what was said.
    func finish() {
        guard listening else { return }
        let heard = stopListening()
        guard heard.count >= Self.minimumSamples else {
            hud.hide()
            return
        }
        hud.show(.writing)
        let language = speech.onDeviceModel.map(speech.languageHint(forModel:)) ?? speech.language
        let receivingApp = target
        let style = settings.writingStyle(forApp: receivingApp?.bundleIdentifier)
        let replacements = settings.wordReplacements
        Task { [weak self, speech] in
            do throws(SpeechError) {
                let raw = try await speech.transcribe(heard, onFallback: speech.showProviderFallback).text
                let english = SpokenLanguage.isEnglish(hint: language, text: raw)
                let cleaned = DictationCleanup.clean(raw, style: style, replacements: replacements, english: english)
                self?.insert(cleaned, into: receivingApp)
            } catch {
                self?.hud.show(.message(error.message))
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

    private func insert(_ text: String, into app: NSRunningApplication?) {
        guard !text.allSatisfy(\.isWhitespace) else {
            hud.show(.message("Nothing heard"))
            return
        }
        hud.hide()
        lastText = text
        clips.add(ClipboardItem.text(text, sourceApp: Self.source))
        PasteController.pasteText(text, axPermission: axPermission, previousApp: app)
    }

    private func stopListening() -> [Float] {
        listening = false
        limit?.cancel()
        limit = nil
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
