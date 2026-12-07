// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Carbon

/// The keys Yank gives its own commands. A key another app already holds is skipped and logged; the command
/// still runs from the launcher.
@MainActor
final class CommandKeys {
    struct Assignment {
        /// A command id: a `YankCommandID` raw value.
        let name: String
        let keyCode: Int
        let modifiers: HotkeyModifiers
    }

    static let assignments: [Assignment] = [
        Assignment(name: YankCommandID.pastePlainText.rawValue, keyCode: kVK_ANSI_V,
                   modifiers: HotkeyModifiers(shift: true, command: true, option: true))
    ]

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
