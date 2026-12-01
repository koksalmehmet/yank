// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherConfirmation {
    struct Target: Equatable {
        let commandID: LauncherCommand.ID
        let action: LauncherCommand.Action
        let prompt: String
        var processIdentifier: Int32? = nil
        var launchDate: Date? = nil
    }

    static let timeout = Duration.seconds(5)
    private let now: () -> ContinuousClock.Instant
    private var deadline: ContinuousClock.Instant?
    private(set) var target: Target?

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    mutating func arm(_ target: Target) {
        self.target = target
        deadline = now().advanced(by: Self.timeout)
    }

    mutating func confirm(for commandID: LauncherCommand.ID) -> Target? {
        defer { cancel() }
        guard let target, target.commandID == commandID, let deadline, now() < deadline else { return nil }
        return target
    }

    mutating func selectionChanged(to selection: Target?) -> Bool {
        guard let target, target != selection else { return false }
        cancel()
        return true
    }

    mutating func cancel() {
        target = nil
        deadline = nil
    }
}
