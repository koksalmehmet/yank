// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum YankActionEffect: String, Codable, Sendable {
    case reads, changes, sends

    var needsApproval: Bool { self != .reads }
}
