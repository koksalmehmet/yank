// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import NaturalLanguage

/// Text as paragraphs of sentences, numbered across the whole text. A saved page keeps the number of the
/// sentence where read-aloud stopped, so every device must split the text the same way: blank lines make
/// paragraphs, and the system's sentence rules split each paragraph.
nonisolated struct ReadablePage {
    struct Paragraph: Identifiable {
        let id: Int
        let sentences: [String]
        let firstSentence: Int

        var text: String { sentences.joined(separator: " ") }
    }

    let paragraphs: [Paragraph]
    let sentenceCount: Int

    var sentences: [String] { paragraphs.flatMap(\.sentences) }

    init(_ text: String) {
        var paragraphs: [Paragraph] = []
        var next = 0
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
        }
        self.paragraphs = paragraphs
        sentenceCount = next
    }

    /// The paragraph that holds a sentence, or the last one when the number is past the end.
    func paragraph(containing sentence: Int) -> Paragraph? {
        paragraphs.last { $0.firstSentence <= sentence }
    }
}
