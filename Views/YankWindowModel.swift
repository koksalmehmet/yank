// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

enum YankKey {
    static let title = LauncherSetting.launcher.name
    static let spotlightDefault = ShortcutCandidate(keyCode: UInt16(kVK_Space), modifiers: .init(command: true))
    static let optionSpace = ShortcutCandidate(keyCode: UInt16(kVK_Space), modifiers: .init(option: true))
}

@MainActor
enum SpotlightShortcut {
    private static let domain = "com.apple.symbolichotkeys" as CFString
    private static let preference = "AppleSymbolicHotKeys" as CFString
    private static let showSpotlight = "64"

    static func current() -> ShortcutCandidate? {
        if !CFPreferencesAppSynchronize(domain) {
            Log.hotkey.debug("Could not refresh Spotlight shortcut preferences.")
        }
        let shortcuts = CFPreferencesCopyAppValue(preference, domain) as? NSDictionary
        guard let entry = shortcuts?[showSpotlight] as? NSDictionary else { return YankKey.spotlightDefault }
        guard entry["enabled"] as? Bool != false else { return nil }
        guard let value = entry["value"] as? NSDictionary,
              let parameters = value["parameters"] as? [Int], parameters.count >= 3,
              let code = UInt16(exactly: parameters[1]),
              let mask = UInt(exactly: parameters[2]) else { return YankKey.spotlightDefault }
        let flags = NSEvent.ModifierFlags(rawValue: mask)
        return ShortcutCandidate(keyCode: code, modifiers: .init(
            shift: flags.contains(.shift), command: flags.contains(.command),
            option: flags.contains(.option), control: flags.contains(.control)
        ))
    }
}

@MainActor
@Observable
final class YankWindowModel {
    enum ShortcutState: Equatable {
        case ready, spotlight, reserved, occupied, missing
    }

    let settings: SettingsManager
    let store: ClipboardStore
    let status: AppStatus
    let permissions: YankPermissions
    let launcher: LauncherModel
    let settingsNavigation = YankSettingsNavigation()
    let clearHistory: () -> Void

    private let hud = YankActionHUD()
    private let installShortcut: (ShortcutCandidate) -> Bool
    private(set) var setup: SettingsManager.SetupKind?
    private var previewingSetup = false
    private var setupKey: ShortcutCandidate
    private var registration = ShortcutState.missing
    private(set) var recording = false
    private(set) var held = HotkeyModifiers()
    private(set) var recordingSequence = 0
    private(set) var error: String?
    private(set) var settingsError: String?
    private(set) var accessibilityDeferred = false

    init(settings: SettingsManager, store: ClipboardStore, status: AppStatus, permissions: YankPermissions,
         launcher: LauncherModel, clearHistory: @escaping () -> Void,
         installShortcut: @escaping (ShortcutCandidate) -> Bool) {
        self.settings = settings
        self.store = store
        self.status = status
        self.permissions = permissions
        self.launcher = launcher
        self.clearHistory = clearHistory
        self.installShortcut = installShortcut
        setupKey = settings.openShortcut
    }

    var canStart: Bool {
        !recording && registration == .ready
    }

    func openSetup(_ kind: SettingsManager.SetupKind, preview: Bool = false) {
        guard setup == nil else { return }
        previewingSetup = preview
        setupKey = settings.openShortcut
        setup = kind
        refresh()
    }

    var shortcutRegistrationWarning: String? {
        status.hotkeyRegistrationFailed ? "The Yank key could not register." : nil
    }

    func resetForClose() {
        launcher.toolLibrary.review.deny()
        hud.dismiss()
        stopRecording()
        launcher.cancelRecordingKey()
        setup = nil
        registration = .missing
        error = nil
        settingsError = nil
        accessibilityDeferred = false
    }

    var shortcut: ShortcutCandidate { setup == nil ? settings.openShortcut : setupKey }

    var state: ShortcutState { registration }

    func refresh() {
        permissions.accessibility.refresh()
        guard setup != nil else { return }
        registration = validate(setupKey, spotlight: SpotlightShortcut.current())
    }

    func start() -> Bool {
        refresh()
        guard canStart else { return false }
        guard !previewingSetup else { return true }
        guard installShortcut(setupKey) else {
            refresh()
            error = "The Yank key could not register. Choose another key and try again."
            return false
        }
        settings.finishYankSetup(key: setupKey)
        return true
    }

    func toggleRecording() {
        let wasRecording = recording
        stopRecording()
        launcher.cancelRecordingKey()
        if !wasRecording { recording = true }
    }

    func stopRecording() {
        recording = false
        held = HotkeyModifiers()
        settingsError = nil
    }

    func cancelRecording() {
        stopRecording()
        launcher.cancelRecordingKey()
    }

    func updateModifiers(_ modifiers: HotkeyModifiers) {
        for _ in Set(modifiers.toArray()).subtracting(held.toArray()) {
            Feedback.emit(.capture, allowsSound: false, settings: settings.feedbackSettings)
        }
        held = modifiers
    }

    func record(_ candidate: ShortcutCandidate) {
        guard recording else { return }
        save(candidate)
    }

    func recordRegisteredShortcut(_ candidate: ShortcutCandidate) -> Bool {
        if recording {
            if candidate.conflictsWithReservedShortcut {
                recordingConflict(candidate.displayString)
            } else {
                record(candidate)
            }
            return true
        }
        if launcher.recordingKeyFor != nil, setup == nil {
            launcher.recordKey(candidate)
            return true
        }
        return false
    }

    func recordingConflict(_ key: String?) {
        settingsError = key.map { "\($0) is reserved by macOS. Try another shortcut." }
    }

    func useOptionSpace() {
        save(YankKey.optionSpace)
    }

    func allowAccessibility() {
        if !permissions.accessibility.openSetupSettings() {
            error = "Open Privacy & Security in System Settings to allow Yank to paste."
        }
    }

    func deferAccessibility() {
        guard !accessibilityDeferred else { return }
        accessibilityDeferred = true
        hud.show(.init(message: "Yank will copy instead."), on: NSApp.keyWindow?.screen)
    }

    func showMemoryFeedback(_ message: String, undo: (@MainActor () -> Bool)? = nil) {
        hud.show(.init(message: message, undo: undo), on: NSApp.keyWindow?.screen)
    }

    func freeSpotlight() {
        let pane = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Shortcuts")
        if let pane, NSWorkspace.shared.open(pane) { return }
        error = "Open Keyboard Shortcuts in System Settings to free the key."
    }

    private func save(_ candidate: ShortcutCandidate) {
        stopRecording()
        let result = validate(candidate, spotlight: SpotlightShortcut.current())
        if setup != nil {
            setupKey = candidate
            error = nil
            refresh()
        } else {
            guard result == .ready else {
                settingsError = message(result, chord: candidate)
                return
            }
            settings.setHotkey(keyCode: candidate.keyCode, modifiers: candidate.modifiers)
        }
        guard result == .ready else { return }
        recordingSequence += 1
        Feedback.emit(.pin, settings: settings.feedbackSettings)
    }

    func message(_ state: ShortcutState, chord: ShortcutCandidate) -> String? {
        switch state {
        case .ready: nil
        case .spotlight: "Spotlight uses \(chord.displayString)."
        case .reserved: chord.reservedShortcutMessage
        case .occupied: "\(chord.displayString) could not register. Try another shortcut."
        case .missing: "Record a shortcut to continue."
        }
    }

    private func validate(_ candidate: ShortcutCandidate, spotlight: ShortcutCandidate?) -> ShortcutState {
        if candidate == spotlight { return .spotlight }
        if candidate.conflictsWithReservedShortcut { return .reserved }
        if candidate == settings.openShortcut, HotkeyRegistry().isRegistered() { return .ready }
        return HotkeyRegistry.canRegister(candidate) ? .ready : .occupied
    }
}
