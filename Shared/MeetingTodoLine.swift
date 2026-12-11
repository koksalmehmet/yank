// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The to-do lines of meeting notes, as the model is asked to write them and as they are read back:
/// `<task> | <owner, or nothing> | <due date as YYYY-MM-DD, or nothing>`. Older replies with two parts still read.
enum MeetingTodoLine {
    struct Todo: Equatable {
        let text: String
        let owner: String?
        /// 12:00 local time on the due day, when the line carried a usable date.
        let due: Date?
    }

    /// The shape of one to-do line, for the prompt.
    static let form = "<task> | <who owns it, or nothing> | <due date as YYYY-MM-DD, or nothing>"

    private static let dueHour = 12
    /// Owner or due parts a model writes to say there is none.
    private static let emptyWords: Set<String> = ["nothing", "none", "no one", "nobody", "-"]
    private static let maxDaysFromMeeting = 366
    private static let dateFieldLengths = [4, 2, 2]

    /// The calendar for due dates: Gregorian whatever the device's calendar setting, in the device's time zone.
    private static var isoCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// The sentences that tell the model which day the meeting was and when to give a due date.
    static func dueRule(meeting: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = isoCalendar
        formatter.dateFormat = "EEEE yyyy-MM-dd"
        return "The meeting took place on \(formatter.string(from: meeting)). Give a due date only when the "
            + "transcript names or clearly implies one, such as \"by Friday\" or \"next week\" (use that week's "
            + "Friday), and never one you would guess."
    }

    /// One to-do line without its bullet. Nil when it has no task. A due part that is not a real YYYY-MM-DD date
    /// within a year of the meeting is dropped, and the to-do keeps its task and owner. An owner or due part that reads
    /// "nothing", "none", "no one" or "-" counts as not set.
    static func parse(_ item: String, meeting: Date) -> Todo? {
        let parts = item.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let text = parts.first, !text.isEmpty else { return nil }
        let owner = parts.count > 1 ? setValue(parts[1]) : nil
        let due = parts.count > 2 ? setValue(parts[2]).flatMap { dueDate($0, meeting: meeting) } : nil
        return Todo(text: text, owner: owner, due: due)
    }

    /// To-dos from freshly written notes, where one that says the same as an existing to-do (compared trimmed, in one
    /// Unicode form and ignoring case) keeps that to-do's id and done mark, so a ticked to-do does not come back unticked.
    static func carryingOver(_ fresh: [SavedTodo], from existing: [SavedTodo]) -> [SavedTodo] {
        var unmatched = existing
        return fresh.map { todo in
            let words = sameness(todo.text)
            guard let index = unmatched.firstIndex(where: { sameness($0.text) == words }) else { return todo }
            let old = unmatched.remove(at: index)
            return SavedTodo(id: old.id, text: todo.text, done: old.done, owner: todo.owner, due: todo.due)
        }
    }

    /// A trimmed part, or nil when it is empty or says there is nothing.
    private static func setValue(_ part: String) -> String? {
        part.isEmpty || emptyWords.contains(part.lowercased()) ? nil : part
    }

    private static func sameness(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func dueDate(_ text: String, meeting: Date) -> Date? {
        let calendar = isoCalendar
        let fields = text.split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == dateFieldLengths.count,
              zip(fields, dateFieldLengths).allSatisfy({ $0.count == $1 && $0.allSatisfy(\.isASCIIDigit) }),
              let year = Int(fields[0]), let month = Int(fields[1]), let day = Int(fields[2]),
              let due = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: dueHour))
        else { return nil }
        // A day that does not exist, such as 2026-02-30, is moved to the next month by the calendar; refuse it.
        let found = calendar.dateComponents([.year, .month, .day], from: due)
        guard found.year == year, found.month == month, found.day == day,
              let away = calendar.dateComponents(
                  [.day], from: calendar.startOfDay(for: meeting), to: calendar.startOfDay(for: due)).day,
              abs(away) <= maxDaysFromMeeting
        else { return nil }
        return due
    }
}

extension SavedTodo {
    /// A value below this is a time in seconds; every date in the sync format is milliseconds.
    private static let secondsLimit: Int64 = 100_000_000_000
    private static let millisecondsPerSecond = 1_000.0

    /// A due day as the record stores it: milliseconds since 1970.
    static func storedDue(_ day: Date) -> Int64 {
        Int64((day.timeIntervalSince1970 * millisecondsPerSecond).rounded())
    }

    /// The due day, whether a device stored it in milliseconds or in seconds.
    var dueDay: Date? {
        due.map { Date(timeIntervalSince1970: $0 < Self.secondsLimit ? Double($0) : Double($0) / Self.millisecondsPerSecond) }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
