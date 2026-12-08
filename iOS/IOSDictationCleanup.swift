// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Tidies dictated text with fixed rules: fillers out, spoken punctuation in, spacing and capitals fixed, then
/// the person's own replacements. The filler words and spoken marks are English, so they are only looked for when
/// the text is.
enum IOSDictationCleanup {
    private static let fillers = ["um", "uh", "erm", "uhm", "hmm"]
    private static let spokenMarks: [(words: String, mark: String)] = [
        ("question mark", "?"), ("exclamation mark", "!"), ("exclamation point", "!"), ("full stop", "."),
        ("comma", ","), ("colon", ":"), ("semicolon", ";"), ("new paragraph", "\n\n"),
        ("new line", "\n")
    ]
    private static let sentenceEnders: Set<Character> = [".", "!", "?"]

    static func clean(_ text: String, replacements: [WordReplacement], english: Bool) -> String {
        var result = text
        if english {
            for filler in fillers {
                result = result.replacingOccurrences(
                    of: "\\b\(filler)\\b[,.]?\\s*", with: "", options: [.regularExpression, .caseInsensitive]
                )
            }
            for (words, mark) in spokenMarks {
                result = result.replacingOccurrences(
                    of: "\\s*[,.]?\\s*\\b\(words)\\b[,.]?", with: mark, options: [.regularExpression, .caseInsensitive]
                )
            }
        }
        for replacement in replacements where !replacement.from.isEmpty {
            result = result.replacingOccurrences(
                of: "\\b\(NSRegularExpression.escapedPattern(for: replacement.from))\\b",
                with: NSRegularExpression.escapedTemplate(for: replacement.to),
                options: [.regularExpression, .caseInsensitive]
            )
        }
        result = result.replacingOccurrences(of: "[ \t]{2,}", with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: " +([,.!?;:])", with: "$1", options: .regularExpression)
        return capitalised(result.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The first letter, and the first letter after a sentence end, in capitals.
    private static func capitalised(_ text: String) -> String {
        var result = ""
        var atStart = true
        for character in text {
            if atStart, character.isLetter {
                result += character.uppercased()
                atStart = false
            } else {
                result.append(character)
                if sentenceEnders.contains(character) || character.isNewline {
                    atStart = true
                } else if !character.isWhitespace {
                    atStart = false
                }
            }
        }
        return result
    }
}
