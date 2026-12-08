// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The words under a Saved row's name, the same on the Mac and the iPhone.
enum SavedRowWords {
    private static let abbreviatedDay = Date.FormatStyle().day().month(.abbreviated)
    private static let millisecondsPerSecond = 1_000.0

    static func detail(for record: SavedRecord, filesStayLocal: Bool, fileIsHere: Bool) -> String? {
        switch record.kind {
        case .note:
            return "note"
        case .page:
            return "saved \(record.createdAt.formatted(abbreviatedDay))"
        case .meeting:
            guard let started = record.startedAt else { return "meeting" }
            guard let ended = record.endedAt else { return "meeting · \(started.formatted(abbreviatedDay))" }
            let minutes = max(1, Int(ended.timeIntervalSince(started) / 60))
            return "meeting · \(minutes) min"
        case .file:
            var parts: [String] = []
            if let size = record.size {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
            }
            if filesStayLocal {
                parts.append("Kept on this device")
            } else if !fileIsHere {
                parts.append("Not downloaded")
            }
            return parts.joined(separator: " · ")
        case nil:
            return nil
        }
    }

    /// The words beside a to-do: who owns it and the day it is due, such as "You · Fri".
    static func detail(for todo: SavedTodo) -> String? {
        let due = todo.due.map {
            Date(timeIntervalSince1970: Double($0) / millisecondsPerSecond).formatted(.dateTime.weekday(.abbreviated))
        }
        let parts = [todo.owner, due].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension SavedRecord {
    /// A meeting's notes as plain text, for copying.
    var notesText: String {
        var parts: [String] = []
        if !summary.isEmpty { parts.append("Summary\n\(summary)") }
        if !decisions.isEmpty { parts.append("Decisions\n" + decisions.map { "- \($0)" }.joined(separator: "\n")) }
        if !todos.isEmpty {
            parts.append("To-dos\n" + todos.map { todo in
                "- \(todo.text)" + (SavedRowWords.detail(for: todo).map { " (\($0))" } ?? "")
            }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }
}
