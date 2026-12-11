// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Carbon

/// The keys Yank gives its own commands. A key another app already holds is skipped and logged; the command
/// still runs from the launcher.
@MainActor
final class CommandKeys {
    struct Assignment {
        /// A command id (a `YankCommandID` raw value) or a window layout (`windows.` and a placement's raw value).
        let name: String
        let keyCode: Int
        let modifiers: HotkeyModifiers
    }

    static let windowPrefix = "windows."

    private static let controlOption = HotkeyModifiers(option: true, control: true)

    static let assignments: [Assignment] = [
        Assignment(name: YankCommandID.pastePlainText.rawValue, keyCode: kVK_ANSI_V,
                   modifiers: HotkeyModifiers(shift: true, command: true, option: true)),
        layout(.leftHalf, kVK_LeftArrow),
        layout(.rightHalf, kVK_RightArrow),
        layout(.topHalf, kVK_UpArrow),
        layout(.bottomHalf, kVK_DownArrow),
        layout(.topLeft, kVK_ANSI_U),
        layout(.topRight, kVK_ANSI_I),
        layout(.bottomLeft, kVK_ANSI_J),
        layout(.bottomRight, kVK_ANSI_K),
        layout(.leftThird, kVK_ANSI_D),
        layout(.centerThird, kVK_ANSI_F),
        layout(.rightThird, kVK_ANSI_G),
        layout(.leftTwoThirds, kVK_ANSI_E),
        layout(.rightTwoThirds, kVK_ANSI_T),
        layout(.maximize, kVK_Return),
        layout(.center, kVK_ANSI_C),
        layout(.nextDisplay, kVK_ANSI_N),
        Assignment(name: YankCommandID.restoreWindow.rawValue, keyCode: kVK_Delete, modifiers: controlOption),
        Assignment(name: YankCommandID.pasteLastDictation.rawValue, keyCode: kVK_ANSI_V, modifiers: controlOption),
        Assignment(name: YankCommandID.save.rawValue, keyCode: kVK_ANSI_S, modifiers: controlOption)
    ]

    private static func layout(_ placement: LauncherWindowPlacement, _ keyCode: Int) -> Assignment {
        Assignment(name: windowPrefix + placement.rawValue, keyCode: keyCode, modifiers: controlOption)
    }

    private let fire: @MainActor (String) -> Void

    init(fire: @escaping @MainActor (String) -> Void) {
        self.fire = fire
    }

    func register() {
        for (index, assignment) in Self.assignments.enumerated() {
            guard let keyCode = UInt16(exactly: assignment.keyCode) else { continue }
            let name = assignment.name
            let registered = HotkeyRegistry.registerCommand(
                slot: HotkeyRegistry.commandSlotBase + UInt32(index), keyCode: keyCode, modifiers: assignment.modifiers
            ) { [fire = self.fire] in fire(name) }
            if !registered { Log.hotkey.error("Could not register the key for \(name, privacy: .public).") }
        }
    }

    func unregister() {
        for index in Self.assignments.indices {
            HotkeyRegistry.unregisterCommand(slot: HotkeyRegistry.commandSlotBase + UInt32(index))
        }
    }
}
