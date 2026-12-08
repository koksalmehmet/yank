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

    /// The speaker ids a Mac meeting uses: the microphone is you, the sound of the call is them.
    static let you = SavedSpeaker(id: "S1", name: "You")
    static let them = SavedSpeaker(id: "S2", name: "Them")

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
