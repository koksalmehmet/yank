// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The text of a saved page as paragraphs of sentences, numbered across the whole page. The numbers are what
/// the page record keeps as the place you stopped.
struct ReaderText {
    struct Paragraph: Identifiable {
        let id: Int
        let sentences: [String]
        let firstSentence: Int

        var text: String { sentences.joined(separator: " ") }
    }

    private static let wordsPerMinute = 220
    private static let endMarks: Set<Character> = [".", "!", "?", "…"]
    private static let cjkEndMarks: Set<Character> = ["。", "！", "？"]
    private static let closingMarks: Set<Character> = ["”", "’", "\"", "'", ")", "]", "»", "」", "』", "）", "】", "〕", "》"]
    private static let lineSpaces = CharacterSet(charactersIn: " \t")

    let paragraphs: [Paragraph]
    let sentenceCount: Int
    let wordCount: Int

    init(_ text: String) {
        var paragraphs: [Paragraph] = []
        var next = 0
        var words = 0
        for block in Self.blocks(of: text) {
            let sentences = Self.sentences(in: block)
            paragraphs.append(Paragraph(id: paragraphs.count, sentences: sentences, firstSentence: next))
            next += sentences.count
            words += block.split(whereSeparator: \.isWhitespace).count
        }
        self.paragraphs = paragraphs
        sentenceCount = next
        wordCount = words
    }

    /// The paragraphs of a text, as the shared rule cuts them: a blank line ends one, a single line break inside
    /// one is a space.
    private static func blocks(of text: String) -> [String] {
        let normalised = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var groups: [[String]] = [[]]
        for line in normalised.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: lineSpaces)
            if !trimmed.isEmpty {
                groups[groups.count - 1].append(trimmed)
            } else if !groups[groups.count - 1].isEmpty {
                groups.append([])
            }
        }
        return groups
            .map { $0.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The sentences of one paragraph, as the shared rule cuts them: after . ! ? … and any closing marks when
    /// whitespace or the end follows, and right after 。！？ either way.
    private static func sentences(in paragraph: String) -> [String] {
        let characters = Array(paragraph)
        var sentences: [String] = []
        var start = 0
        var index = 0
        while index < characters.count {
            guard isEndMark(characters[index]) else {
                index += 1
                continue
            }
            var end = index
            var endsAnywhere = false
            while end < characters.count, isEndMark(characters[end]) {
                endsAnywhere = endsAnywhere || cjkEndMarks.contains(characters[end])
                end += 1
            }
            while end < characters.count, closingMarks.contains(characters[end]) { end += 1 }
            if endsAnywhere || end == characters.count || characters[end].isWhitespace {
                append(characters[start..<end], to: &sentences)
                start = end
            }
            index = end
        }
        append(characters[start...], to: &sentences)
        return sentences
    }

    private static func isEndMark(_ character: Character) -> Bool {
        endMarks.contains(character) || cjkEndMarks.contains(character)
    }

    private static func append(_ characters: ArraySlice<Character>, to sentences: inout [String]) {
        let sentence = String(characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if !sentence.isEmpty { sentences.append(sentence) }
    }

    /// Every sentence, in reading order.
    var sentences: [String] { paragraphs.flatMap(\.sentences) }

    var minutesToRead: Int { max(1, (wordCount + Self.wordsPerMinute - 1) / Self.wordsPerMinute) }

    /// The sentence to start from for a stored place. A place at or past the end means the page was finished, so
    /// it starts from the top.
    func resumeSentence(_ stored: Int) -> Int { stored > 0 && stored < sentenceCount ? stored : 0 }

    /// The paragraph that holds a sentence, or the last one when the number is past the end.
    func paragraph(containing sentence: Int) -> Paragraph? {
        paragraphs.last { $0.firstSentence <= sentence }
    }
}
