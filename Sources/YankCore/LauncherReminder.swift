// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#if os(macOS)
import Foundation

struct LauncherReminder: Sendable {
    private static let dateDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)

    let title: String
    let dueDate: Date?

    init?(parsing text: String) {
        let matches = Self.dateDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        let title = NSMutableString(string: text)
        for match in matches.reversed() {
            title.replaceCharacters(in: match.range, with: " ")
        }
        let words = (title as String).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        self.title = words.joined(separator: " ")
        dueDate = matches.first?.date
    }
}
#endif
