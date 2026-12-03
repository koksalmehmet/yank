// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

enum PasteTextTransform: String, CaseIterable, Sendable {
    case plainText, uppercase, lowercase, titleCase, sentenceCase, trimmed, oneLine, urlEncoded, urlDecoded, json

    private static let smallWords: Set<String> = [
        "a", "an", "and", "as", "at", "but", "by", "for", "in", "nor", "of", "on", "or", "the", "to", "vs"
    ]

    var action: LauncherCommand.Action {
        let title = switch self {
        case .plainText: "Paste as Plain Text"
        case .uppercase: "Paste in UPPERCASE"
        case .lowercase: "Paste in lowercase"
        case .titleCase: "Paste in Title Case"
        case .sentenceCase: "Paste in Sentence case"
        case .trimmed: "Paste Trimmed"
        case .oneLine: "Paste as One Line"
        case .urlEncoded: "Paste URL-Encoded"
        case .urlDecoded: "Paste URL-Decoded"
        case .json: "Paste as JSON"
        }
        return .init(id: rawValue, title: title)
    }

    static func available(for text: String, hasNonPlainContent: Bool = false, locale: Locale = .current) -> [Self] {
        allCases.filter { $0.changedText(text, hasNonPlainContent: hasNonPlainContent, locale: locale) != nil }
    }

    func changedText(_ text: String, hasNonPlainContent: Bool = false, locale: Locale = .current) -> String? {
        if self == .plainText { return hasNonPlainContent && !text.isEmpty ? text : nil }
        guard let result = apply(to: text, locale: locale), !result.utf8.elementsEqual(text.utf8) else { return nil }
        return result
    }

    func apply(to text: String, locale: Locale = .current) -> String? {
        switch self {
        case .plainText: text
        case .uppercase: text.uppercased(with: locale)
        case .lowercase: text.lowercased(with: locale)
        case .titleCase: Self.titleCase(text, locale: locale)
        case .sentenceCase: Self.sentenceCase(text, locale: locale)
        case .trimmed: text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .oneLine: Self.oneLine(text)
        case .urlEncoded: LauncherQuicklink.encodeQuery(text)
        case .urlDecoded: text.removingPercentEncoding
        case .json: OrderedJSON.pretty(text)
        }
    }

    private static func titleCase(_ text: String, locale: Locale) -> String {
        let words = text.matches(of: #/[\p{L}\p{M}\p{N}]+(?:['’][\p{L}\p{M}\p{N}]+)*/#)
        var result = ""
        var start = text.startIndex
        for (index, word) in words.enumerated() {
            result += text[start..<word.range.lowerBound]
            let lower = word.output.lowercased(with: locale)
            let isSmall = smallWords.contains(word.output.lowercased())
            result += index > 0 && index < words.count - 1 && isSmall ? lower : capitalizingFirstLetter(lower, locale: locale)
            start = word.range.upperBound
        }
        return result + text[start...]
    }

    private static func capitalizingFirstLetter(_ word: String, locale: Locale) -> String {
        guard let index = word.firstIndex(where: \.isLetter) else { return word }
        return word[..<index] + String(word[index]).uppercased(with: locale) + word[word.index(after: index)...]
    }

    private static func sentenceCase(_ text: String, locale: Locale) -> String {
        let lower = text.lowercased(with: locale)
        var result = ""
        var needsCapital = true
        var previousWasDigit = false
        for index in lower.indices {
            let character = lower[index]
            if needsCapital, character.isLetter {
                result += String(character).uppercased(with: locale)
                needsCapital = false
            } else {
                result.append(character)
                if character == "!" || character == "?" {
                    needsCapital = true
                } else if character == "." {
                    let next = lower.index(after: index)
                    needsCapital = !previousWasDigit || next == lower.endIndex || !lower[next].isNumber
                }
            }
            previousWasDigit = character.isNumber
        }
        return result
    }

    private static func oneLine(_ text: String) -> String {
        var result = ""
        var whitespace = ""
        var hasLineBreak = false
        for character in text {
            if character.isWhitespace {
                whitespace.append(character)
                hasLineBreak = hasLineBreak || character.isNewline
            } else {
                result += hasLineBreak ? " " : whitespace
                result.append(character)
                whitespace = ""
                hasLineBreak = false
            }
        }
        return result + (hasLineBreak ? " " : whitespace)
    }
}
