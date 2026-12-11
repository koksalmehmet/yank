// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The parts of Saved that belong to meetings: reading a transcript and writing the notes from it.
extension SavedLibrary {
    private static let maxSummaryCharacters = 8_000

    func transcript(of record: SavedRecord) -> MeetingTranscript? {
        guard let data = store.readFile(id: record.id, name: .transcript) else { return nil }
        do {
            return try MeetingTranscript(data: data)
        } catch {
            Log.store.error("Could not read the transcript of a meeting.")
            return nil
        }
    }

    /// Writes the summary, decisions and to-dos of a meeting from its transcript, and returns the meeting.
    @discardableResult
    func writeNotes(for id: UUID, using ai: LibraryAI, via route: LibraryAI.Route) async throws -> SavedRecord {
        guard let record = store.record(id: id), let transcript = transcript(of: record), !transcript.segments.isEmpty else {
            throw LauncherAIError("This meeting has no transcript to write notes from.")
        }
        let notes = try await ai.meetingNotes(from: transcript.text(speakers: record.speakers),
                                              meetingDate: record.meetingDate, via: route)
        let todos = notes.todos.map {
            SavedTodo(id: SavedTodo.newID(), text: $0.text, owner: $0.owner, due: $0.due.map(SavedTodo.storedDue))
        }
        try store.update(id: id) { record, now in
            record.set(.summary, .string(String(notes.summary.prefix(Self.maxSummaryCharacters))), now: now)
            record.setDecisions(notes.decisions, now: now)
            let existing = record.todos
            record.setTodos(MeetingTodoLine.carryingOver(todos, from: existing), now: now)
        }
        guard let written = store.record(id: id) else { throw LauncherAIError("This meeting is gone.") }
        return written
    }
}
