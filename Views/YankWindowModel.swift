// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

enum YankSetupShortcut: CaseIterable {
    case launcher, clipboard

    static let defaultLauncher = ShortcutCandidate(keyCode: UInt16(kVK_Space), modifiers: .init(command: true))
    static let alternateLauncher = ShortcutCandidate(keyCode: UInt16(kVK_Space), modifiers: .init(option: true))

    var title: String { (self == .launcher ? LauncherSetting.launcher : .shortcut).name }
    var other: Self { self == .launcher ? .clipboard : .launcher }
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
        guard let entry = shortcuts?[showSpotlight] as? NSDictionary else { return YankSetupShortcut.defaultLauncher }
        guard entry["enabled"] as? Bool != false else { return nil }
        guard let value = entry["value"] as? NSDictionary,
              let parameters = value["parameters"] as? [Int], parameters.count >= 3,
              let code = UInt16(exactly: parameters[1]),
              let mask = UInt(exactly: parameters[2]) else { return YankSetupShortcut.defaultLauncher }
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
        case ready, spotlight, reserved, duplicate, occupied, missing
    }

    let settings: SettingsManager
    let store: ClipboardStore
    let status: AppStatus
    let permissions: YankPermissions
    let launcher: LauncherModel
    let settingsNavigation = YankSettingsNavigation()
    let clearHistory: () -> Void

    private let hud = YankActionHUD()
    private let installShortcuts: (ShortcutCandidate?, ShortcutCandidate) -> Bool
    private(set) var setup: SettingsManager.SetupKind?
    private var previewingSetup = false
    private var yankKey: ShortcutCandidate?
    var enableICloud = false
    private var clipboardKey: ShortcutCandidate
    private var registration: [YankSetupShortcut: ShortcutState] = [:]
    private(set) var recording: YankSetupShortcut?
    private(set) var held = HotkeyModifiers()
    private(set) var lastRecorded: YankSetupShortcut?
    private(set) var recordingSequence = 0
    private(set) var error: String?
    private(set) var settingsError: String?
    private(set) var accessibilityDeferred = false

    init(settings: SettingsManager, store: ClipboardStore, status: AppStatus, permissions: YankPermissions,
         launcher: LauncherModel, clearHistory: @escaping () -> Void,
         installShortcuts: @escaping (ShortcutCandidate?, ShortcutCandidate) -> Bool) {
        self.settings = settings
        self.store = store
        self.status = status
        self.permissions = permissions
        self.launcher = launcher
        self.clearHistory = clearHistory
        self.installShortcuts = installShortcuts
        clipboardKey = settings.clipboardShortcut
    }

    var canStart: Bool {
        recording == nil && state(.clipboard) == .ready
    }

    func openSetup(_ kind: SettingsManager.SetupKind, preview: Bool = false) {
        guard setup == nil else { return }
        previewingSetup = preview
        yankKey = settings.launcherShortcut
        enableICloud = settings.syncRoute == .icloud
        clipboardKey = settings.clipboardShortcut
        setup = kind
        refresh()
    }

    var shortcutRegistrationWarning: String? {
        if status.hotkeyRegistrationFailed { return "The clipboard history shortcut could not register." }
        if status.launcherHotkeyRegistrationFailed { return "The launcher shortcut could not register." }
        return nil
    }

    func removeLauncherShortcut() {
        guard setup == nil else { return }
        stopRecording()
        settings.setLauncherShortcut(nil)
    }

    func resetForClose() {
        launcher.toolLibrary.review.deny()
        hud.dismiss()
        stopRecording()
        launcher.cancelRecordingKey()
        setup = nil
        registration = [:]
        error = nil
        settingsError = nil
        accessibilityDeferred = false
    }

    func shortcut(_ slot: YankSetupShortcut) -> ShortcutCandidate? {
        switch slot {
        case .launcher: setup == nil ? settings.launcherShortcut : yankKey
        case .clipboard: setup == nil ? settings.clipboardShortcut : clipboardKey
        }
    }

    func state(_ slot: YankSetupShortcut) -> ShortcutState {
        registration[slot] ?? .missing
    }

    func refresh() {
        permissions.accessibility.refresh()
        guard setup != nil else { return }
        let spotlight = SpotlightShortcut.current()
        registration[.clipboard] = validate(clipboardKey, against: nil, spotlight: spotlight)
        registration[.launcher] = validate(yankKey, against: clipboardKey, spotlight: spotlight)
    }

    var canEnableICloud: Bool {
        settings.syncRoute == .off && CloudContainerProvisioning.isProvisioned(for: ClipboardController.cloudContainerID)
    }

    func start() -> Bool {
        refresh()
        guard canStart else { return false }
        guard !previewingSetup else { return true }
        let launcher = state(.launcher) == .ready ? yankKey : nil
        guard installShortcuts(launcher, clipboardKey) else {
            refresh()
            error = "The clipboard shortcut could not register. Choose another key and try again."
            return false
        }
        settings.finishYankSetup(launcher: status.launcherHotkeyRegistrationFailed ? nil : launcher, clipboard: clipboardKey)
        if enableICloud, canEnableICloud { settings.setSyncEnabled(true) }
        return true
    }

    func toggleRecording(_ slot: YankSetupShortcut) {
        let wasRecording = recording == slot
        stopRecording()
        launcher.cancelRecordingKey()
        if !wasRecording { recording = slot }
    }

    func stopRecording() {
        recording = nil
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
        guard let recording else { return }
        save(candidate, for: recording)
    }

    func recordRegisteredShortcut(_ candidate: ShortcutCandidate) -> Bool {
        if recording != nil {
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

    func useAlternate(_ slot: YankSetupShortcut) {
        save(YankSetupShortcut.alternateLauncher, for: slot)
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

    private func save(_ candidate: ShortcutCandidate, for slot: YankSetupShortcut) {
        stopRecording()
        let result = validate(candidate, against: setup != nil && slot == .clipboard ? nil : shortcut(slot.other),
                              spotlight: SpotlightShortcut.current())
        if setup != nil {
            switch slot {
            case .launcher: yankKey = candidate
            case .clipboard: clipboardKey = candidate
            }
            error = nil
            refresh()
        } else {
            guard result == .ready else {
                settingsError = message(result, chord: candidate)
                return
            }
            switch slot {
            case .launcher: settings.setLauncherShortcut(candidate)
            case .clipboard: settings.setHotkey(keyCode: candidate.keyCode, modifiers: candidate.modifiers)
            }
        }
        guard result == .ready else { return }
        lastRecorded = slot
        recordingSequence += 1
        Feedback.emit(.pin, settings: settings.feedbackSettings)
    }

    func message(_ state: ShortcutState, chord: ShortcutCandidate) -> String? {
        switch state {
        case .ready: nil
        case .spotlight: "Spotlight uses \(chord.displayString)."
        case .reserved: chord.reservedShortcutMessage
        case .duplicate: "The other Yank key uses \(chord.displayString)."
        case .occupied: "\(chord.displayString) could not register. Try another shortcut."
        case .missing: "Record a shortcut to continue."
        }
    }

    private func validate(_ candidate: ShortcutCandidate?, against other: ShortcutCandidate?,
                          spotlight: ShortcutCandidate?) -> ShortcutState {
        guard let candidate else { return .missing }
        if candidate == spotlight { return .spotlight }
        if candidate.conflictsWithReservedShortcut { return .reserved }
        if candidate == other { return .duplicate }
        if candidate == settings.clipboardShortcut, HotkeyRegistry().isRegistered() { return .ready }
        if candidate == settings.launcherShortcut, HotkeyRegistry(slot: .launcher).isRegistered() { return .ready }
        return HotkeyRegistry.canRegister(candidate) ? .ready : .occupied
    }
}
