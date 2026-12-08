// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// What a meeting said: the `transcript` file of a Saved meeting (`docs/SYNC-ITEMS.md`, "Meeting").
nonisolated struct MeetingTranscript: Codable, Equatable, Sendable {
    struct Segment: Codable, Equatable, Sendable, Identifiable {
        /// A speaker id such as `S1`, named by the record's `speakers`.
        let speaker: String
        /// Milliseconds from the start of the meeting.
        let start: Int64
        let end: Int64
        let text: String

        var id: String { "\(speaker)-\(start)" }
    }

    /// The speakers of a Mac meeting: the microphone is you, the sound of the call is them. With the speaker
    /// model, people in the room are "Speaker 1" to "Speaker 4" instead of you, and "Them" keeps its own id.
    static let maxRoomSpeakers = 4
    static let you = SavedSpeaker(id: "S1", name: "You")
    static let them = SavedSpeaker(id: "S2", name: "Them")

    /// The person the speaker model counts as `number`, from 1. Their ids follow "You" and "Them".
    static func speaker(_ number: Int) -> SavedSpeaker {
        SavedSpeaker(id: "S\(number + 2)", name: "Speaker \(number)")
    }

    var segments: [Segment]

    func data() throws -> Data {
        try JSONEncoder().encode(self)
    }

    init(segments: [Segment]) {
        self.segments = segments
    }

    init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
    }

    /// The transcript as plain lines, `You: …`, for a writer of notes.
    func text(speakers: [SavedSpeaker]) -> String {
        let names = Dictionary(speakers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return segments.map { "\(names[$0.speaker] ?? $0.speaker): \($0.text)" }.joined(separator: "\n")
    }
}
