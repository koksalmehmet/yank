// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherSelectionShortcut {
    enum Decision: Equatable { case open, close, showSelection }

    private static let interval: TimeInterval = 0.4
    private var openedAt: TimeInterval?

    mutating func press(at time: TimeInterval, isOpen: Bool, isEmpty: Bool) -> Decision {
        guard isOpen else {
            openedAt = time
            return .open
        }
        defer { reset() }
        guard isEmpty, let openedAt, time >= openedAt, time <= openedAt + Self.interval else { return .close }
        return .showSelection
    }

    mutating func reset() { openedAt = nil }
}

struct LauncherHotkeyLatch {
    static let releaseTimeout: TimeInterval = 0.25
    private var pressedAt: TimeInterval?

    mutating func press(at time: TimeInterval) -> Bool {
        if let pressedAt, time < pressedAt + Self.releaseTimeout { return false }
        pressedAt = time
        return true
    }

    mutating func release() { pressedAt = nil }
}
