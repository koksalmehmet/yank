// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import SwiftUI
import UIKit

private func clockText(milliseconds: Int64) -> String {
    let seconds = max(0, Int(milliseconds / 1_000))
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

/// Names a meeting and starts recording it.
struct IOSMeetingStartView: View {
    let recorder: IOSMeetingRecorder
    let started: () -> Void
    @State private var name = ""
    @State private var events: [IOSMeetingCalendar.Event] = []
    @State private var loadedCalendar = false
    @State private var starting = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                TextField("Meeting name", text: $name)
                    .submitLabel(.done)
            }
            Section {
                if !loadedCalendar {
                    Button("Use an event from your calendar") { Task { await loadCalendar() } }
                } else if events.isEmpty {
                    Text("No events right now.").foregroundStyle(.secondary)
                }
                ForEach(events) { event in
                    Button {
                        name = event.title
                    } label: {
                        LabeledContent(event.title) { Text(event.start, style: .time) }
                    }
                    .foregroundStyle(.primary)
                }
            }
            if let message = recorder.message {
                Section { Text(message).foregroundStyle(Color.yankDanger) }
            }
            Section {
                Button(starting ? "Starting…" : "Start recording", action: start)
                    .disabled(starting)
            }
        }
        .navigationTitle("Record a meeting")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private func loadCalendar() async {
        events = await IOSMeetingCalendar.nearbyEvents()
        loadedCalendar = true
        if name.isEmpty, let first = events.first { name = first.title }
    }

    private func start() {
        starting = true
        Task {
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let began = await recorder.start(name: title.isEmpty ? "Meeting" : title, group: nil)
            starting = false
            if began {
                started()
                dismiss()
            }
        }
    }
}

/// The meeting in progress: its name, who is speaking and when, and the button that ends it.
struct IOSMeetingRecordingView: View {
    private static let recordingDotSize: CGFloat = 8

    let recorder: IOSMeetingRecorder
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let problem = recorder.listeningProblem { statusText(problem) }
            if let notice = recorder.transcriptionNotice { statusText(notice) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(recorder.lines) { line in
                            VStack(alignment: .leading, spacing: Space.xs) {
                                HStack {
                                    Text(speakerName(of: line)).fontWeight(.semibold)
                                    Spacer()
                                    Text(clockText(milliseconds: line.startMs)).monospacedDigit()
                                }
                                .font(.yank(.footnote))
                                .foregroundStyle(.secondary)
                                Text(line.text).font(.yank(.body))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, Space.xl)
                            .padding(.vertical, Space.lg)
                            .id(line.id)
                            .accessibilityElement(children: .combine)
                            Divider()
                        }
                    }
                }
                .onChange(of: recorder.lines.count) {
                    if let last = recorder.lines.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            footer
        }
        .background(Color.yankSurface)
        .onChange(of: recorder.transcriptionNotice) { _, notice in
            if let notice { UIAccessibility.post(notification: .announcement, argument: notice) }
        }
        .confirmationDialog("Throw this recording away?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard recording", role: .destructive) { Task { await recorder.discard() } }
        }
    }

    private func statusText(_ text: String) -> some View {
        Text(text)
            .font(.yank(.footnote))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.md)
    }

    private var header: some View {
        HStack {
            Text(recorder.title).font(.yank(.headline)).lineLimit(1)
            Spacer()
            if recorder.phase == .writing {
                Text("Writing notes…").font(.yank(.footnote)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: Space.sm) {
                    Circle().fill(Color.red).frame(width: Self.recordingDotSize, height: Self.recordingDotSize)
                    Text("Recording").font(.yank(.footnote)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.lg)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var footer: some View {
        VStack(spacing: Space.lg) {
            Button {
                Task { await recorder.stop() }
            } label: {
                Label("Stop and write notes", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(recorder.phase != .recording)
            Button("Discard", role: .destructive) { confirmingDiscard = true }
                .disabled(recorder.phase != .recording)
        }
        .padding(Space.xl)
    }

    private func speakerName(of line: IOSMeetingRecorder.Line) -> String {
        line.speaker.map { "Speaker \($0)" } ?? ""
    }
}

/// A recorded meeting: the notes, the to-dos, and the transcript with its speakers.
struct IOSMeetingView: View {
    let recordID: UUID
    let store: IOSSavedStore
    @State private var segments: [Segment] = []
    @State private var renaming: SavedSpeaker?
    @State private var newName = ""
    @State private var audioExists = false
    @State private var showsTranscript = false
    @State private var asksMeetings = false
    @State private var problem: String?

    struct Segment: Identifiable, Decodable {
        let id = UUID()
        let speaker: String
        let start: Int64
        let end: Int64
        let text: String

        private enum CodingKeys: String, CodingKey { case speaker, start, end, text }
    }

    private struct TranscriptFile: Decodable {
        let segments: [Segment]
    }

    private var record: SavedRecord? { store.record(id: recordID) }

    var body: some View {
        List {
            if let record {
                if showsTranscript {
                    speakersAndTranscript(of: record)
                } else {
                    notes(of: record)
                }
                Section {
                    if record.hasTranscript {
                        Button(showsTranscript ? "Show notes" : "Show transcript") { showsTranscript.toggle() }
                    }
                    Button("Copy notes") { UIPasteboard.general.string = record.notesText }
                        .disabled(record.notesText.isEmpty)
                    if IOSLibraryAI.isAvailable {
                        Button("Ask about meetings") { asksMeetings = true }
                    }
                }
                if record.hasAudio || audioExists {
                    Section {
                        if store.hasFile(id: recordID, name: .content),
                           let file = store.fileURL(id: recordID, name: .content) {
                            SavedAudioPlayer(file: file, allowsDownload: true)
                        } else if record.hasAudio {
                            Text("Recording not downloaded").foregroundStyle(.secondary)
                        } else if audioExists {
                            Button("Delete recording", role: .destructive) {
                                IOSMeetingAudio.delete(recordID)
                                audioExists = IOSMeetingAudio.exists(recordID)
                            }
                        }
                    }
                }
                if let problem { Section { Text(problem).foregroundStyle(Color.yankDanger) } }
            }
        }
        .navigationTitle(record?.name ?? "Meeting")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: recordID) { load() }
        .sheet(isPresented: $asksMeetings) {
            NavigationStack { IOSAskSavedView(store: store, meetingsOnly: true) }
        }
        .alert("Rename speaker", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save", action: saveName)
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func notes(of record: SavedRecord) -> some View {
        if !record.summary.isEmpty {
            Section("Summary") { Text(record.summary) }
        }
        if !record.decisions.isEmpty {
            Section("Decisions") {
                ForEach(record.decisions, id: \.self) { Text($0) }
            }
        }
        if !record.todos.isEmpty {
            Section("To-dos") {
                ForEach(record.todos) { todo in
                    Button { toggle(todo) } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(todo.text)
                                if let detail = SavedRowWords.detail(for: todo, meetingDate: record.meetingDate) {
                                    Text(detail).font(.yank(.footnote)).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(todo.done ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private func speakersAndTranscript(of record: SavedRecord) -> some View {
        if !record.speakers.isEmpty {
            Section("Speakers") {
                ForEach(record.speakers, id: \.id) { speaker in
                    Button {
                        newName = speaker.name
                        renaming = speaker
                    } label: {
                        LabeledContent(speaker.name) { Image(systemName: "pencil").accessibilityHidden(true) }
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
        if !segments.isEmpty {
            Section("Transcript") {
                ForEach(segments) { segment in
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(label(for: segment, in: record))
                            .font(.yank(.footnote, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(segment.text)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// "Speaker 2 · 03:12", or only the time when the meeting has no speaker names.
    private func label(for segment: Segment, in record: SavedRecord) -> String {
        let time = clockText(milliseconds: segment.start)
        let speaker = name(of: segment.speaker, in: record)
        return speaker.isEmpty ? time : "\(speaker) · \(time)"
    }

    private func name(of id: String, in record: SavedRecord) -> String {
        record.speakers.first { $0.id == id }?.name ?? ""
    }

    private func load() {
        audioExists = IOSMeetingAudio.exists(recordID)
        guard record?.hasTranscript == true else { return }
        guard let data = store.readFile(id: recordID, name: .transcript) else {
            problem = "The transcript is not on this iPhone yet."
            return
        }
        do {
            segments = try JSONDecoder().decode(TranscriptFile.self, from: data).segments
        } catch {
            clipStoreLog.error("Could not read a meeting transcript.")
            problem = "Yank couldn’t read the transcript."
        }
    }

    private func toggle(_ todo: SavedTodo) {
        update { record, now in
            var todos = record.todos
            guard let index = todos.firstIndex(where: { $0.id == todo.id }) else { return }
            todos[index].done.toggle()
            record.setTodos(todos, now: now)
        }
    }

    private func saveName() {
        guard let speaker = renaming else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { record, now in
            var speakers = record.speakers
            guard let index = speakers.firstIndex(where: { $0.id == speaker.id }) else { return }
            speakers[index].name = trimmed
            record.setSpeakers(speakers, now: now)
        }
    }

    private func update(_ change: (inout SavedRecord, Date) -> Void) {
        do {
            try store.update(id: recordID, change)
            problem = nil
        } catch {
            clipStoreLog.error("Could not change a meeting.")
            problem = "Yank couldn’t keep that change."
        }
    }
}
