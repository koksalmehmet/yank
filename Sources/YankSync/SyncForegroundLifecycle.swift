// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum SyncForegroundLifecycle: Equatable {
    case ready
    case suspended
    case resuming(UUID)
    case stopped

    var canRun: Bool { self == .ready }
    var isStopped: Bool { self == .stopped }

    mutating func suspend() {
        if !isStopped { self = .suspended }
    }

    mutating func beginResume(id: UUID) -> Bool {
        guard self == .suspended else { return false }
        self = .resuming(id)
        return true
    }

    mutating func finishResume(id: UUID, cancelled: Bool) -> Bool {
        guard self == .resuming(id) else { return false }
        self = cancelled ? .suspended : .ready
        return !cancelled
    }
}
