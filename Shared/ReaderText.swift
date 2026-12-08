// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import NaturalLanguage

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

    let paragraphs: [Paragraph]
    let sentenceCount: Int
    let wordCount: Int

    init(_ text: String) {
        var paragraphs: [Paragraph] = []
        var next = 0
        var words = 0
        for block in text.components(separatedBy: "\n\n") {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = trimmed
            var sentences: [String] = []
            tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
                let sentence = trimmed[range].trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty { sentences.append(sentence) }
                return true
            }
            guard !sentences.isEmpty else { continue }
            paragraphs.append(Paragraph(id: paragraphs.count, sentences: sentences, firstSentence: next))
            next += sentences.count
            words += trimmed.split(whereSeparator: \.isWhitespace).count
        }
        self.paragraphs = paragraphs
        sentenceCount = next
        wordCount = words
    }

    /// Every sentence, in reading order.
    var sentences: [String] { paragraphs.flatMap(\.sentences) }

    var minutesToRead: Int { max(1, (wordCount + Self.wordsPerMinute - 1) / Self.wordsPerMinute) }

    /// The paragraph that holds a sentence, or the last one when the number is past the end.
    func paragraph(containing sentence: Int) -> Paragraph? {
        paragraphs.last { $0.firstSentence <= sentence }
    }
}
