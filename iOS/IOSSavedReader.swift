// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import NaturalLanguage
import SwiftUI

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

    var minutesToRead: Int { max(1, (wordCount + Self.wordsPerMinute - 1) / Self.wordsPerMinute) }

    /// The paragraph that holds a sentence, or the last one when the number is past the end.
    func paragraph(containing sentence: Int) -> Paragraph? {
        paragraphs.last { $0.firstSentence <= sentence }
    }
}

/// A saved page in the reader: the readable text, and where you stopped.
struct IOSSavedReader: View {
    let recordID: UUID
    let store: IOSSavedStore
    @State private var text: ReaderText?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var record: SavedRecord? { store.record(id: recordID) }

    var body: some View {
        Group {
            if let record {
                content(for: record)
            } else {
                ContentUnavailableView { Text("This page was deleted.") }
            }
        }
        .background(Color.yankSurface)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            if let url = record?.address.flatMap { URL(string: $0) } {
                ToolbarItem(placement: .secondaryAction) {
                    Button { openURL(url) } label: { Label("Open original", systemImage: "arrow.up.right") }
                }
            }
        }
        .task(id: recordID) { load() }
    }

    @ViewBuilder private func content(for record: SavedRecord) -> some View {
        if let text {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xl) {
                        header(for: record, text: text)
                        ForEach(text.paragraphs) { paragraph in
                            Text(paragraph.text)
                                .font(.system(.body, design: .serif))
                                .lineSpacing(Space.xs)
                                .textSelection(.enabled)
                                .id(paragraph.id)
                        }
                    }
                    .padding(Space.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear {
                    if record.readIndex > 0, let paragraph = text.paragraph(containing: record.readIndex) {
                        proxy.scrollTo(paragraph.id, anchor: .top)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: Space.xl) {
                header(for: record, text: nil)
                Text("Only the address is saved.")
                    .font(.yank(.subheadline))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(Space.xl)
        }
    }

    private func header(for record: SavedRecord, text: ReaderText?) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(record.title.isEmpty ? record.name : record.title)
                .font(.yank(.title2, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(details(for: record, text: text))
                .font(.yank(.subheadline))
                .foregroundStyle(.secondary)
            if text != nil, record.readIndex > 0 {
                Text("Opens where you left off")
                    .font(.yank(.footnote))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func details(for record: SavedRecord, text: ReaderText?) -> String {
        let host = record.address.flatMap { URL(string: $0)?.host() }
        let reading = text.map { "\($0.minutesToRead) min read" }
        let saved = "saved \(record.createdAt.formatted(Date.FormatStyle().day().month(.abbreviated)))"
        return [host, reading, saved].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() {
        guard let record, record.hasText, let data = store.readFile(id: recordID, name: .text) else {
            text = nil
            return
        }
        text = ReaderText(String(decoding: data, as: UTF8.self))
    }
}
