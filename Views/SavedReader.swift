// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Observation
import PDFKit
import SwiftUI

/// The state of one Saved item open in its panel.
@MainActor
@Observable
final class SavedReaderModel {
    private static let saveDelay: Duration = .milliseconds(600)
    private static let readDelay: Duration = .seconds(2)

    private(set) var record: SavedRecord
    var draft: String
    private(set) var summary: String?
    private(set) var answer: String?
    private(set) var working = false
    private(set) var message: String?
    let page: ReaderText
    let speech: ReadAloud
    let transcript: MeetingTranscript?
    var showsTranscript = false
    private(set) var notesRoute = LibraryAI.Route.onDevice
    private let library: SavedLibrary
    private let settings: LauncherAISettings
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReadIndex = 0

    init(record: SavedRecord, library: SavedLibrary, settings: LauncherAISettings, speech: ReadAloud) {
        self.record = record
        self.library = library
        self.settings = settings
        self.speech = speech
        draft = record.text
        page = ReaderText(library.pageText(of: record) ?? "")
        transcript = record.kind == .meeting ? library.transcript(of: record) : nil
    }

    var title: String { record.name.isEmpty ? (record.kind?.fallbackTitle ?? "") : record.name }
    var savedFile: URL? {
        guard library.store.hasFile(id: record.id, name: .content) else { return nil }
        return library.store.fileURL(id: record.id, name: .content)
    }

    var canUseOwnProvider: Bool { settings.hasCloudProvider }

    /// What the reader reads aloud: the page, or the note as it is now.
    var readableText: String {
        record.kind == .note ? draft : page.paragraphs.map(\.text).joined(separator: "\n\n")
    }

    var isReading: Bool { speech.state == .speaking }

    /// Reads the page or note aloud, or stops. A page starts where it was left and keeps the place.
    func toggleReading() {
        if isReading {
            speech.stop()
        } else if record.kind == .page {
            speech.play(page.sentences, from: record.readIndex) { [weak self] reached in self?.keepPlace(at: reached) }
        } else {
            speech.play(ReaderText(draft).sentences, from: 0)
        }
    }

    private func keepPlace(at sentence: Int) {
        guard record.kind == .page, sentence != record.readIndex else { return }
        do {
            try library.store.update(id: record.id) { record, now in record.setReadIndex(sentence, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            Log.store.warning("Could not keep the reading place.")
        }
    }

    /// Keeps the note a moment after the last keystroke. Its name follows its first line until it is renamed.
    func noteChanged() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.saveDelay) } catch { return }
            self?.commitNote()
        }
    }

    func commitNote() {
        saveTask?.cancel()
        let text = draft
        guard record.kind == .note, text != record.text else { return }
        do {
            if library.store.record(id: record.id) == nil {
                guard !text.allSatisfy(\.isWhitespace) else { return }
                let note = SavedRecord.note(id: record.id, text: text, now: Date(), deviceName: ThisMac.name)
                try library.store.save(note)
                record = note
                return
            }
            try library.store.update(id: record.id) { record, now in record.setText(text, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            message = "Could not save this note."
        }
    }

    /// Keeps the first sentence of the furthest paragraph shown, a moment after the reading stops moving.
    func reached(sentence index: Int) {
        guard index > max(record.readIndex, pendingReadIndex) else { return }
        pendingReadIndex = index
        readTask?.cancel()
        readTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.readDelay) } catch { return }
            self?.commitReadIndex()
        }
    }

    private func commitReadIndex() {
        readTask?.cancel()
        let index = pendingReadIndex
        guard record.kind == .page, index > record.readIndex else { return }
        do {
            try library.store.update(id: record.id) { record, now in record.setReadIndex(index, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            Log.store.warning("Could not keep the reading place.")
        }
    }

    func move(toGroup group: String?) {
        do {
            try library.store.update(id: record.id) { record, now in record.setGroup(group, now: now) }
            if let current = library.store.record(id: record.id) { record = current }
        } catch {
            message = "Could not move this item."
        }
    }

    /// How long the meeting ran, as "38 min".
    var duration: String? {
        guard record.kind == .meeting, let started = record.startedAt, let ended = record.endedAt else { return nil }
        let minutes = max(1, Int((ended.timeIntervalSince(started) / 60).rounded()))
        return "\(minutes) min"
    }

    /// The notes as plain text, for copying.
    var notesText: String { record.notesText }

    func copyNotes() {
        message = PasteController.copyTextToClipboard(notesText) == nil ? "Could not copy the notes." : nil
    }

    func writeNotes(via route: LibraryAI.Route) {
        run { [self] ai in
            record = try await library.writeNotes(for: record.id, using: ai, via: route)
            notesRoute = route
        }
    }

    func summarise(via route: LibraryAI.Route) {
        run { [self] ai in summary = try await ai.summarise(readableText, via: route) }
    }

    func ask(_ question: String, via route: LibraryAI.Route) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        run { [self] ai in
            let text = try SavedQuestionContext.text(for: record) { library.store.readFile(id: record.id, name: $0) }
            answer = try await ai.answer(trimmed, about: text, via: route)
        }
    }

    func suggestGroup(via route: LibraryAI.Route) {
        run { [self] ai in
            let group = try await ai.suggestGroup(for: readableText, via: route)
            if !group.isEmpty { move(toGroup: group) }
        }
    }

    func stop() {
        speech.stop()
        commitNote()
        commitReadIndex()
        work?.cancel()
    }

    private func run(_ operation: @escaping @MainActor (LibraryAI) async throws -> Void) {
        work?.cancel()
        working = true
        message = nil
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await operation(LibraryAI(settings: settings))
            } catch let failure as LauncherAIError {
                message = failure.message
            } catch is CancellationError {
                return
            } catch {
                message = "The model could not complete the request."
            }
            working = false
        }
    }
}

struct SavedReaderView: View {
    @Bindable var model: SavedReaderModel
    let groups: [String]
    let height: CGFloat
    let openOriginal: () -> Void
    let exportVoice: () -> Void
    let delete: () -> Void
    let close: () -> Void
    @State private var asking = false
    @State private var question = ""
    @State private var askRoute = LibraryAI.Route.onDevice
    @FocusState private var editingNote: Bool

    private static let speakerWidth: CGFloat = 72

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let answer = model.answer {
                ScrollView { Text(answer).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .padding(Space.lg)
                    .frame(maxHeight: height / 2)
                Divider()
            }
            content
            Divider()
            footer
        }
        .frame(height: height)
        .background(Color.yankSurface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.title)
        .alert("Ask about this item", isPresented: $asking) {
            TextField("Question", text: $question)
            Button("Ask") {
                model.ask(question, via: askRoute)
                question = ""
            }
            Button("Cancel", role: .cancel) { question = "" }
        }
    }

    private var header: some View {
        HStack(spacing: Space.md) {
            Button(action: close) { Image(systemName: "chevron.left") }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .keyboardShortcut(.cancelAction)
            Text(model.title).font(.yankHeading(TypeScale.title))
                .tracking(-TypeScale.title * 0.02)
                .lineLimit(1)
            if model.record.kind == .meeting, let started = model.record.startedAt {
                Text("· " + started.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                    .font(.yankBody(TypeScale.input)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Space.md)
            if let group = model.record.group {
                Text(group).font(.yankBody(TypeScale.control)).foregroundStyle(.secondary)
            }
            if let duration = model.duration {
                Text(duration).font(.yankBody(TypeScale.control)).foregroundStyle(.secondary)
            }
        }
        .padding(Space.lg)
    }

    @ViewBuilder
    private var content: some View {
        switch model.record.kind {
        case .note:
            TextEditor(text: $model.draft)
                .font(.yankBody(TypeScale.body))
                .scrollContentBackground(.hidden)
                .padding(Space.md)
                .onChange(of: model.draft) { model.noteChanged() }
                .focused($editingNote)
                .task {
                    await Task.yield()
                    if !Task.isCancelled { editingNote = true }
                }
                .accessibilityLabel("Note")
        case .page:
            page
        case .meeting:
            meeting
        case .file:
            if let file = model.savedFile, let document = PDFDocument(url: file) {
                SavedPDFReader(document: document)
            } else {
                ContentUnavailableView("PDF unavailable", systemImage: "doc")
            }
        case .voice:
            voice
        case nil:
            Spacer()
        }
    }

    private var voice: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if let file = model.savedFile {
                    if let type = model.record.voiceFileType {
                        SavedAudioPlayer(file: file, type: type)
                    }
                    Button("Show audio file", action: exportVoice)
                } else {
                    Text("Recording not downloaded").foregroundStyle(.secondary)
                }
                if let transcript = model.record.voiceTranscript {
                    Text(transcript).textSelection(.enabled)
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Space.lg) {
                    Text(pageSubtitle).font(.yankBody(TypeScale.caption)).foregroundStyle(.secondary)
                    if let summary = model.summary {
                        Text(summary)
                            .font(.yankBody(TypeScale.body))
                            .textSelection(.enabled)
                        Divider()
                    }
                    if model.page.paragraphs.isEmpty {
                        Text("This page has no text to show. Open the original to read it.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.page.paragraphs) { paragraph in
                        Text(paragraph.text)
                            .font(.yankBody(TypeScale.body))
                            .lineSpacing(Space.xs)
                            .textSelection(.enabled)
                            .id(paragraph.id)
                            .onAppear { model.reached(sentence: paragraph.firstSentence) }
                    }
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                let place = model.page.resumeSentence(model.record.readIndex)
                if place > 0, let paragraph = model.page.paragraph(containing: place) {
                    proxy.scrollTo(paragraph.id, anchor: .top)
                }
            }
            .onChange(of: model.speech.sentence) { _, sentence in
                guard model.isReading, let paragraph = model.page.paragraph(containing: sentence) else { return }
                withAnimation { proxy.scrollTo(paragraph.id, anchor: .top) }
            }
        }
    }

    private var pageSubtitle: String {
        let host = model.record.address.flatMap { URL(string: $0)?.host } ?? ""
        let reading = model.page.paragraphs.isEmpty ? "" : "\(model.page.minutesToRead) min read"
        let saved = model.record.createdAt.formatted(.dateTime.day().month(.abbreviated))
        return [host, reading, "saved \(saved)"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder
    private var meeting: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.record.hasAudio {
                Group {
                    if let file = model.savedFile {
                        SavedAudioPlayer(file: file, allowsDownload: true)
                    } else {
                        Text("Recording not downloaded").foregroundStyle(.secondary)
                    }
                }
                .padding(Space.lg)
            }
            if model.showsTranscript, let transcript = model.transcript {
                transcriptList(transcript)
            } else {
                notes
            }
        }
    }

    private func transcriptList(_ transcript: MeetingTranscript) -> some View {
        let names = Dictionary(model.record.speakers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(transcript.segments) { segment in
                    HStack(alignment: .firstTextBaseline, spacing: Space.lg) {
                        Text(names[segment.speaker] ?? segment.speaker)
                            .font(.yankBody(TypeScale.caption, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.speakerWidth, alignment: .leading)
                        Text(segment.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.clock(milliseconds: segment.start))
                            .font(.yankBody(TypeScale.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, Space.sm)
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.system(size: TypeScale.body))
            .padding(Space.xl)
        }
    }

    private static func clock(milliseconds: Int64) -> String {
        let seconds = Int(milliseconds / 1_000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.lg) {
                if !model.record.summary.isEmpty { section("Summary") { Text(model.record.summary) } }
                if !model.record.decisions.isEmpty {
                    section("Decisions") { ForEach(model.record.decisions, id: \.self) { Text($0) } }
                }
                if !model.record.todos.isEmpty {
                    section("To-dos") {
                        ForEach(model.record.todos) { todo in
                            HStack {
                                Label(todo.text, systemImage: todo.done ? "checkmark.square" : "square")
                                Spacer(minLength: Space.md)
                                if let detail = SavedRowWords.detail(for: todo, meetingDate: model.record.meetingDate) {
                                    Text(detail).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .font(.system(size: TypeScale.body))
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Body: View>(_ title: String, @ViewBuilder _ body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text(title).font(.yankBody(TypeScale.control, weight: .semibold)).foregroundStyle(.secondary)
            body()
        }
    }

    private var idleNote: String {
        switch model.record.kind {
        case .page: return "Opens where you left off"
        case .meeting: return model.notesRoute == .ownProvider ? "Written with your provider" : "Written on this Mac"
        default: return ""
        }
    }

    private var footer: some View {
        HStack(spacing: Space.md) {
            Text(model.message ?? (model.working ? "Working…" : idleNote))
                .font(.yankBody(TypeScale.caption))
                .foregroundStyle(model.message == nil ? Color.secondary : Color.yankDanger)
                .lineLimit(1)
            Spacer(minLength: Space.md)
            if model.record.kind == .meeting {
                if model.transcript != nil {
                    Button(model.showsTranscript ? "Show notes" : "Show transcript") { model.showsTranscript.toggle() }
                }
                Button("Copy notes") { model.copyNotes() }.disabled(model.notesText.isEmpty)
                Button(model.record.summary.isEmpty ? "Write notes" : "Write again") { model.writeNotes(via: .onDevice) }
                    .disabled(model.working || model.transcript == nil)
            } else if model.record.kind == .note || model.record.kind == .page {
                if model.record.kind != .note || !model.draft.isEmpty {
                    Button(action: model.toggleReading) {
                        Label(model.isReading ? "Stop reading" : "Read aloud",
                              systemImage: model.isReading ? "stop.fill" : "play.fill")
                    }
                }
                Button("Summarise") { model.summarise(via: .onDevice) }.disabled(model.working)
            }
            Menu {
                if model.record.kind != .file {
                    Button("Ask about this item") {
                        askRoute = .onDevice
                        asking = true
                    }
                    .disabled(model.working)
                    if model.canUseOwnProvider {
                        Button("Ask with your provider") {
                            askRoute = .ownProvider
                            asking = true
                        }
                        .disabled(model.working)
                    }
                }
                if model.canUseOwnProvider, model.record.kind == .meeting {
                    Button("Write notes with your provider") { model.writeNotes(via: .ownProvider) }
                } else if model.canUseOwnProvider, model.record.kind == .note || model.record.kind == .page {
                    Button("Summarise with your provider") { model.summarise(via: .ownProvider) }
                }
                if model.record.kind == .note || model.record.kind == .page {
                    Button("Suggest a group") { model.suggestGroup(via: .onDevice) }
                }
                Menu("Move to group") {
                    ForEach(groups, id: \.self) { group in Button(group) { model.move(toGroup: group) } }
                    if model.record.group != nil { Button("No group") { model.move(toGroup: nil) } }
                }
                if model.record.address != nil { Button("Open original", action: openOriginal) }
                Divider()
                Button("Delete", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, Space.lg)
        .frame(height: 48)
    }
}

private struct SavedPDFReader: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
