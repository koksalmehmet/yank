// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The words under a Saved row's name, the same on the Mac and the iPhone.
enum SavedRowWords {
    private static let abbreviatedDay = Date.FormatStyle().day().month(.abbreviated)
    /// Due days read the same on every platform: the Gregorian calendar, whatever the device's calendar setting.
    private static let gregorian = Calendar(identifier: .gregorian)
    private static let dueDayFormat = Date.FormatStyle(calendar: gregorian).day().month(.abbreviated)
    private static let dueWeekdayFormat = Date.FormatStyle(calendar: gregorian).weekday(.abbreviated)
    /// A due day this close after the meeting is shown as a weekday; a later one as a date.
    private static let weekdayWindowDays = 6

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
            return "meeting · \(minutes) min" + (record.hasAudio && filesStayLocal ? " · Kept on this device" : "")
        case .voice:
            let duration = Duration.milliseconds(record.durationMs ?? 0).formatted(.time(pattern: .minuteSecond))
            if filesStayLocal { return "voice · \(duration) · Kept on this device" }
            return fileIsHere ? "voice · \(duration)" : "voice · \(duration) · Not downloaded"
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

    /// The words beside a to-do: who owns it and the day it is due, such as "You · Fri", or "You · 19 Dec" when the
    /// day is not within a week after the meeting.
    static func detail(for todo: SavedTodo, meetingDate: Date) -> String? {
        let due = todo.dueDay.map { dueWords($0, meetingDate: meetingDate) }
        let parts = [todo.owner, due].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func dueWords(_ due: Date, meetingDate: Date) -> String {
        var calendar = gregorian
        calendar.timeZone = .current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: meetingDate),
                                           to: calendar.startOfDay(for: due)).day
        if let days, (0...weekdayWindowDays).contains(days) {
            return due.formatted(dueWeekdayFormat)
        }
        return due.formatted(dueDayFormat)
    }
}

extension SavedRecord {
    /// The day a meeting took place: when it started, else when its record was made.
    var meetingDate: Date { startedAt ?? createdAt }

    /// A meeting's notes as plain text, for copying.
    var notesText: String {
        var parts: [String] = []
        if !summary.isEmpty { parts.append("Summary\n\(summary)") }
        if !decisions.isEmpty { parts.append("Decisions\n" + decisions.map { "- \($0)" }.joined(separator: "\n")) }
        if !todos.isEmpty {
            parts.append("To-dos\n" + todos.map { todo in
                "- \(todo.text)" + (SavedRowWords.detail(for: todo, meetingDate: meetingDate).map { " (\($0))" } ?? "")
            }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }
}
