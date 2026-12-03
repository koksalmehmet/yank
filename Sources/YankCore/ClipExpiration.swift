// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum ClipLifetime: Int, CaseIterable, Sendable {
    case thirtySeconds = 30
    case oneMinute = 60
    case fiveMinutes = 300

    var label: String {
        switch self {
        case .thirtySeconds: "30 s"
        case .oneMinute: "1 min"
        case .fiveMinutes: "5 min"
        }
    }
}

struct ClipExpiration: Hashable, Sendable {
    let beginsAt: Date
    let endsAt: Date

    init(beginsAt: Date, lifetime: ClipLifetime) {
        self.beginsAt = beginsAt
        self.endsAt = beginsAt.addingTimeInterval(TimeInterval(lifetime.rawValue))
    }

    func hasExpired(at date: Date) -> Bool { date >= endsAt }

    func remainingFraction(at date: Date) -> Double {
        min(1, max(0, endsAt.timeIntervalSince(date) / endsAt.timeIntervalSince(beginsAt)))
    }
}
