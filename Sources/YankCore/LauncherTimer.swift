// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

struct LauncherTimer: Sendable {
    private static let unitSeconds: [Character: UInt32] = ["h": 3600, "m": 60, "s": 1]

    let duration: Duration
    let label: String?

    init?(parsing text: String) {
        var seconds: UInt32 = 0
        var label: String?
        for token in text.split(whereSeparator: \.isWhitespace) {
            let digits = token.dropLast()
            guard let unit = token.lowercased().last, let multiplier = Self.unitSeconds[unit],
                  !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                label = text[token.startIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            guard let value = UInt32(digits) else { return nil }
            let (part, partOverflow) = value.multipliedReportingOverflow(by: multiplier)
            let (total, totalOverflow) = seconds.addingReportingOverflow(part)
            guard !partOverflow, !totalOverflow else { return nil }
            seconds = total
        }
        guard seconds > 0 else { return nil }
        duration = .seconds(seconds)
        self.label = label
    }

    var preview: String {
        let time = duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return "Timer for \(time)" + (label.map { " · \($0)" } ?? "")
    }
}
