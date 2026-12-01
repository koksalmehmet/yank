// SPDX-FileCopyrightText: 2026 Samir Patil and the Buffer contributors
// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only AND MIT

import SwiftUI
import AppKit
import Carbon.HIToolbox

struct ShortcutCandidate: Equatable {
    let keyCode: UInt16
    let modifiers: HotkeyModifiers

    private static let reservedCommandKeyCodes: Set<UInt16> = [
        12, 13, 9, 8, 7, 0, 6, 4, 46, 50, UInt16(kVK_ANSI_Comma),
    ]

    private static let reservedControlCommandKeyCodes: Set<UInt16> = [
        49, 12,
    ]

    private static let specialKeys: [UInt16: (label: String, character: Int)] = [
        UInt16(kVK_Return): ("↩", NSCarriageReturnCharacter),
        UInt16(kVK_ANSI_KeypadEnter): ("⌤", NSEnterCharacter),
        UInt16(kVK_Delete): ("⌫", NSBackspaceCharacter),
        UInt16(kVK_ForwardDelete): ("⌦", NSDeleteCharacter),
        UInt16(kVK_Home): ("↖", NSHomeFunctionKey),
        UInt16(kVK_End): ("↘", NSEndFunctionKey),
        UInt16(kVK_PageUp): ("⇞", NSPageUpFunctionKey),
        UInt16(kVK_PageDown): ("⇟", NSPageDownFunctionKey),
        UInt16(kVK_UpArrow): ("↑", NSUpArrowFunctionKey),
        UInt16(kVK_DownArrow): ("↓", NSDownArrowFunctionKey),
        UInt16(kVK_LeftArrow): ("←", NSLeftArrowFunctionKey),
        UInt16(kVK_RightArrow): ("→", NSRightArrowFunctionKey),
    ]

    private var keyName: String { keyCodeNames[keyCode] ?? Self.specialKeys[keyCode]?.label ?? "?" }

    var menuKeyEquivalent: String? {
        if let special = Self.specialKeys[keyCode], let scalar = UnicodeScalar(special.character) {
            return String(scalar)
        }
        if keyCode == UInt16(kVK_Space) { return " " }
        guard let name = keyCodeNames[keyCode] else { return nil }
        if name.count == 1 { return name.lowercased() }
        if name.hasPrefix("F"), let number = Int(name.dropFirst()),
           let scalar = UnicodeScalar(NSF1FunctionKey + number - 1) {
            return String(scalar)
        }
        return nil
    }

    var conflictsWithReservedShortcut: Bool {
        let commandOnly = modifiers.command && !modifiers.shift && !modifiers.option && !modifiers.control
        if commandOnly && Self.reservedCommandKeyCodes.contains(keyCode) { return true }

        let controlCommandOnly = modifiers.control && modifiers.command && !modifiers.shift && !modifiers.option
        if controlCommandOnly && Self.reservedControlCommandKeyCodes.contains(keyCode) { return true }

        return false
    }

    var displayString: String {
        modifiers.displayString + keyName
    }

    var keycaps: [String] {
        modifiers.displayString.map(String.init) + [keyName]
    }

    var reservedShortcutMessage: String {
        "\(displayString) is reserved by macOS. Try another shortcut."
    }
}

enum YankShortcutGate {
    @MainActor
    static func rejection(
        _ candidate: ShortcutCandidate,
        ignoring storageKey: String?,
        rowKeys: [String: [String]],
        toolKeys: [String: YankToolKey],
        launcher: ShortcutCandidate?,
        clipboard: ShortcutCandidate
    ) -> String? {
        if candidate.conflictsWithReservedShortcut {
            return "\(candidate.displayString) is reserved by macOS."
        }
        let mods = candidate.modifiers
        let commandOnly = mods.command && !mods.shift && !mods.option && !mods.control
        let name = keyCodeNames[candidate.keyCode]
        let yankChord = (commandOnly && (["K", "E", "N", "Y", ","].contains(name ?? "") || name.flatMap(Int.init) != nil))
            || (mods.command && mods.shift && !mods.option && !mods.control && name == "P")
            || (mods.command && mods.option && !mods.shift && !mods.control && name == "C")
            || (commandOnly && [36, 51, 76].contains(candidate.keyCode))
        if candidate == launcher || candidate == clipboard || candidate == SpotlightShortcut.current() || yankChord {
            return "\(candidate.displayString) is already in use."
        }
        let value = [String(candidate.keyCode)] + mods.toArray()
        if rowKeys.contains(where: { $0.key != storageKey && $0.value == value }) {
            return "\(candidate.displayString) is already assigned to a result."
        }
        if toolKeys.contains(where: { _, tool in
            tool.keyCode == candidate.keyCode && HotkeyModifiers(from: tool.modifiers) == mods
        }) {
            return "\(candidate.displayString) is already assigned to a tool."
        }
        return nil
    }
}

/// Records keyboard shortcuts when active. Validates each candidate against the
/// reserved-shortcut set before committing; conflicts are surfaced to the caller so the
/// recorder can stay armed and announce the rejection.
struct KeyRecorder: NSViewRepresentable {
    let isRecording: Bool
    let onRecord: (UInt16, HotkeyModifiers) -> Void
    let onConflict: (String?) -> Void
    var onCancel: (() -> Void)? = nil
    var onModifiers: ((HotkeyModifiers) -> Void)? = nil

    func makeNSView(context: Context) -> KeyRecorderView {
        let view = KeyRecorderView()
        view.onRecord = onRecord
        view.onConflict = onConflict
        view.onCancel = onCancel
        view.onModifiers = onModifiers
        return view
    }

    func updateNSView(_ nsView: KeyRecorderView, context: Context) {
        nsView.onRecord = onRecord
        nsView.onConflict = onConflict
        nsView.onCancel = onCancel
        nsView.onModifiers = onModifiers
        nsView.setRecording(isRecording)
    }

    static func dismantleNSView(_ nsView: KeyRecorderView, coordinator: ()) {
        nsView.setRecording(false)
    }
}

final class KeyRecorderView: NSView {
    private(set) var isRecording = false
    private var eventMonitor: Any?
    var onRecord: ((UInt16, HotkeyModifiers) -> Void)?
    var onConflict: ((String?) -> Void)?
    var onCancel: (() -> Void)?
    var onModifiers: ((HotkeyModifiers) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Record shortcut")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    func setRecording(_ recording: Bool) {
        guard recording != isRecording else { return }
        isRecording = recording
        updateMonitor()
        if recording {
            NSAccessibility.post(element: self, notification: .announcementRequested,
                                 userInfo: [.announcement: "Recording shortcut. Press your new shortcut.",
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    private func updateMonitor() {
        guard isRecording, window != nil else {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
                self.eventMonitor = nil
            }
            return
        }
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecording, let window, window.isKeyWindow,
              event.window == nil || event.window === window else { return event }

        let mods = HotkeyModifiers(
            shift: event.modifierFlags.contains(.shift),
            command: event.modifierFlags.contains(.command),
            option: event.modifierFlags.contains(.option),
            control: event.modifierFlags.contains(.control)
        )
        if event.type == .flagsChanged {
            onModifiers?(mods)
            return event
        }

        let isTab = event.keyCode == UInt16(kVK_Tab)
        if isTab || event.keyCode == UInt16(kVK_Escape) {
            setRecording(false)
            onConflict?(nil)
            onCancel?()
            return isTab ? event : nil
        }
        guard !event.isARepeat else { return nil }

        guard mods.shift || mods.command || mods.option || mods.control else { return nil }

        let candidate = ShortcutCandidate(keyCode: event.keyCode, modifiers: mods)
        if candidate.conflictsWithReservedShortcut {
            onConflict?(candidate.displayString)
            NSAccessibility.post(element: self, notification: .announcementRequested,
                                 userInfo: [.announcement: candidate.reservedShortcutMessage,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
            return nil
        }

        setRecording(false)
        onConflict?(nil)
        onRecord?(event.keyCode, mods)
        return nil
    }
}
