// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// Rule-based clean-up of dictated text: fillers out, spoken punctuation in, spacing and capitals fixed, then the
/// person's word replacements. No model is involved, so it works the same everywhere. The filler words and spoken
/// marks are English, so they are only looked for when the text is.
nonisolated enum DictationCleanup {
    private static let fillers = ["um", "uh", "uhm", "er", "erm", "hmm", "you know", "i mean"]
    private static let concise = ["basically", "actually", "literally", "really"]
    private static let spoken: [(words: String, mark: String)] = [
        ("question mark", "?"), ("exclamation mark", "!"), ("exclamation point", "!"), ("full stop", "."),
        ("period", "."), ("comma", ","), ("colon", ":"), ("semicolon", ";"), ("new paragraph", "\n\n"),
        ("new line", "\n")
    ]

    static func clean(_ text: String, style: WritingStyle, replacements: [WordReplacement], english: Bool) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if style != .verbatim, english {
            result = removing(fillers, from: result)
            if style == .concise { result = removing(concise, from: result) }
            result = speakingPunctuation(result)
        }
        result = tidySpacing(result)
        for replacement in replacements {
            result = replacing(replacement.from, with: replacement.to, in: result)
        }
        if style != .verbatim { result = capitalised(result, endingWithPeriod: style == .formal) }
        return result
    }

    private static func removing(_ words: [String], from text: String) -> String {
        words.reduce(text) { partial, word in
            partial.replacingOccurrences(
                of: "(?i)(^|[\\s,])\(NSRegularExpression.escapedPattern(for: word))(?=[\\s,.!?]|$)[,]?",
                with: "$1", options: .regularExpression
            )
        }
    }

    private static func speakingPunctuation(_ text: String) -> String {
        spoken.reduce(text) { partial, entry in
            partial.replacingOccurrences(
                of: "(?i)\\s*\\b\(NSRegularExpression.escapedPattern(for: entry.words))\\b", with: entry.mark,
                options: .regularExpression
            )
        }
    }

    private static func tidySpacing(_ text: String) -> String {
        text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " ([,.!?:;])", with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "([,.!?:;])(?=[^\\s\\d,.!?:;)\\\"'”])", with: "$1 ", options: .regularExpression)
            .replacingOccurrences(of: " ?\\n ?", with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacing(_ from: String, with to: String, in text: String) -> String {
        guard !from.isEmpty else { return text }
        return text.replacingOccurrences(
            of: "(?i)(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: from))(?![\\p{L}\\p{N}])",
            with: NSRegularExpression.escapedTemplate(for: to), options: .regularExpression
        )
    }

    /// Starts each sentence with a capital, and ends the text with a full stop when the style is formal.
    private static func capitalised(_ text: String, endingWithPeriod: Bool) -> String {
        var output = ""
        var atStart = true
        for character in text {
            if atStart, character.isLetter {
                output += character.uppercased()
                atStart = false
            } else {
                output.append(character)
                if !character.isWhitespace && !".!?\n".contains(character) { atStart = false }
            }
            if ".!?\n".contains(character) { atStart = true }
        }
        if endingWithPeriod, let last = output.last, last.isLetter || last.isNumber { output += "." }
        return output
    }
}
