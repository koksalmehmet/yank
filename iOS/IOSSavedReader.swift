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
    /// The groups in use, which the model may suggest from.
    let groups: [String]
    @State private var text: ReaderText?
    @State private var speech = IOSReadAloud()
    @State private var result: AIResult?
    @State private var working = false
    @State private var asking = false
    @State private var question = ""

    private struct AIResult {
        let title: String
        let body: String
        let isError: Bool
    }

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
            if text != nil, IOSLibraryAI.isAvailable {
                ToolbarItem(placement: .secondaryAction) {
                    Button { suggestGroup() } label: { Label("Suggest group", systemImage: "folder") }
                        .disabled(working)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .alert("Ask about this page", isPresented: $asking) {
            TextField("Question", text: $question)
            Button("Ask", action: ask)
            Button("Cancel", role: .cancel) { question = "" }
        }
        .task(id: recordID) { load() }
        .onDisappear { speech.stop() }
    }

    @ViewBuilder private func content(for record: SavedRecord) -> some View {
        if let text {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.xl) {
                        header(for: record, text: text)
                        if let result { resultCard(result) }
                        ForEach(text.paragraphs) { paragraph in
                            Text(spoken(paragraph))
                                .font(.system(.body, design: .serif))
                                .lineSpacing(Space.xs)
                                .textSelection(.enabled)
                                .id(paragraph.id)
                        }
                    }
                    .padding(Space.xl)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: speech.sentence) { _, sentence in
                    guard speech.state == .speaking, let paragraph = text.paragraph(containing: sentence) else { return }
                    withAnimation { proxy.scrollTo(paragraph.id, anchor: .center) }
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

    @ViewBuilder private var actions: some View {
        if text != nil {
            HStack(spacing: Space.lg) {
                Button(readAloudTitle, action: toggleReading)
                if IOSLibraryAI.isAvailable {
                    Button("Summarise", action: summarise).disabled(working)
                    Button("Ask") { asking = true }.disabled(working)
                }
                if working { ProgressView() }
                Spacer()
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
            .background(.bar)
        }
    }

    private func resultCard(_ result: AIResult) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(result.title)
                .font(.yank(.footnote, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(result.body)
                .font(.yank(.body))
                .foregroundStyle(result.isError ? Color.yankDanger : .primary)
                .textSelection(.enabled)
        }
        .padding(Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yankQuietFill, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
    }

    private var readAloudTitle: String {
        switch speech.state {
        case .idle: "Read aloud"
        case .speaking: "Pause"
        case .paused: "Resume"
        }
    }

    private func toggleReading() {
        guard let text else { return }
        switch speech.state {
        case .speaking:
            speech.pause()
        case .paused:
            speech.resume()
        case .idle:
            let id = recordID
            let sentences = text.paragraphs.flatMap(\.sentences)
            speech.play(sentences, from: record?.readIndex ?? 0) { reached in
                do {
                    try store.update(id: id) { $0.setReadIndex(reached, now: $1) }
                } catch {
                    clipStoreLog.error("Could not keep the place in a saved page.")
                }
            }
        }
    }

    /// The paragraph, with the sentence being read marked.
    private func spoken(_ paragraph: ReaderText.Paragraph) -> AttributedString {
        var attributed = AttributedString(paragraph.text)
        let position = speech.sentence - paragraph.firstSentence
        guard speech.state != .idle, paragraph.sentences.indices.contains(position) else { return attributed }
        let before = paragraph.sentences.prefix(position).reduce(0) { $0 + $1.count + 1 }
        let length = paragraph.sentences[position].count
        let start = attributed.index(attributed.startIndex, offsetByCharacters: before)
        let end = attributed.index(start, offsetByCharacters: length)
        attributed[start..<end].backgroundColor = .yankMultiSelect
        return attributed
    }

    private var fullText: String {
        text?.paragraphs.map(\.text).joined(separator: "\n\n") ?? ""
    }

    private func run(_ title: String, _ work: @escaping @Sendable () async throws(IOSLibraryAIError) -> String) {
        working = true
        Task {
            defer { working = false }
            do throws(IOSLibraryAIError) {
                result = AIResult(title: title, body: try await work(), isError: false)
            } catch {
                result = AIResult(title: title, body: error.message, isError: true)
            }
        }
    }

    private func summarise() {
        let source = fullText
        run("Summary") { try await IOSLibraryAI.summary(of: source) }
    }

    private func ask() {
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        question = ""
        guard !asked.isEmpty else { return }
        let source = fullText
        run(asked) { try await IOSLibraryAI.answer(asked, about: source) }
    }

    private func suggestGroup() {
        let source = fullText
        let known = groups
        let id = recordID
        working = true
        Task {
            defer { working = false }
            let name: String?
            do throws(IOSLibraryAIError) {
                name = try await IOSLibraryAI.group(for: source, existing: known)
            } catch {
                result = AIResult(title: "Group", body: error.message, isError: true)
                return
            }
            guard let name else {
                result = AIResult(title: "Group", body: "No group fits this page.", isError: false)
                return
            }
            do {
                try store.update(id: id) { $0.setGroup(name, now: $1) }
                result = AIResult(title: "Group", body: "Added to “\(name)”.", isError: false)
            } catch {
                result = AIResult(title: "Group", body: "Yank couldn’t change the group.", isError: true)
            }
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
