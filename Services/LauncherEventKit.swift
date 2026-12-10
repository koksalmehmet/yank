// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import EventKit
import os

@MainActor
final class LauncherEventKit {
    enum Command {
        case meetings
        case reminder(String)

        var integration: LauncherIntegration {
            switch self {
            case .meetings: .calendar
            case .reminder: .reminders
            }
        }

        init?(query: String) {
            let words = query.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if words.first?.lowercased() == "remind" {
                self = .reminder(words.count == 2 ? String(words[1]) : "")
            } else if ["meeting", "next meeting", "calendar"].contains(
                query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ) {
                self = .meetings
            } else {
                return nil
            }
        }
    }

    static let maximumListed = 50
    private static let defaultEventLength: TimeInterval = 3_600
    private static let upcomingHorizonDays = 30

    private nonisolated static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private nonisolated static let meetingHosts = [
        "zoom.us", "zoom.com", "meet.google.com", "teams.microsoft.com", "teams.live.com",
        "teams.cloud.microsoft", "webex.com", "whereby.com", "gotomeeting.com", "meet.jit.si"
    ]
    private var store: EKEventStore { YankPermissions.shared.eventStore }
    let meetingSearch = MeetingSearch()

    func results(for command: Command, meetings: [LauncherIntegration.Result]) -> [LauncherIntegration.Result] {
        switch command {
        case .meetings:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return meetings
            case .notDetermined:
                return [LauncherIntegration.calendar.result(
                    id: "access", title: "Allow Calendar access", symbol: "calendar", action: .allowCalendarAccess
                ) { await YankPermissions.shared.requestCalendar() }]
            default: return [accessDenied(for: .calendar, symbol: "calendar", request: YankPermissions.shared.requestCalendar)]
            }
        case let .reminder(text):
            guard let request = LauncherReminder(parsing: text) else { return [] }
            switch EKEventStore.authorizationStatus(for: .reminder) {
            case .fullAccess, .notDetermined:
                let due = request.dueDate.map { " · \(Self.dateLabel($0))" } ?? ""
                return [LauncherIntegration.reminders.result(
                    id: "add", title: "Reminder: \(request.title)\(due)", symbol: "checklist", action: .addReminder
                ) { await self.add(request) }]
            default: return [accessDenied(for: .reminders, symbol: "checklist", request: { await YankPermissions.shared.requestReminders() })]
            }
        }
    }

    private func accessDenied(
        for integration: LauncherIntegration, symbol: String, request: @escaping @MainActor @Sendable () async -> Bool
    ) -> LauncherIntegration.Result {
        integration.result(id: "access-denied", title: "\(integration.title) access denied · Open System Settings",
                           symbol: symbol, action: .open, run: request)
    }

    private func add(_ request: LauncherReminder) async -> Bool {
        do {
            _ = try await createReminder(title: request.title, dueDate: request.dueDate)
            return true
        } catch is CancellationError {
            return false
        } catch {
            Log.app.warning("Could not save the reminder.")
            return false
        }
    }

    func addReminder(title: String, dueDate: Date?) async throws -> YankUndoStep {
        let reminder = try await createReminder(title: title, dueDate: dueDate)
        let identifier = reminder.calendarItemIdentifier
        let modification = store.calendarItem(withIdentifier: identifier)?.lastModifiedDate ?? reminder.lastModifiedDate
        return YankUndoStep {
            guard let current = self.store.calendarItem(withIdentifier: identifier) as? EKReminder else {
                throw YankPlanError("Could not find the reminder to undo its creation.")
            }
            guard current.lastModifiedDate == modification, current.title == title, !current.isCompleted else {
                throw YankPlanError("The reminder has changed since Yank created it.")
            }
            try self.store.remove(current, commit: true)
        }
    }

    private func createReminder(title: String, dueDate: Date?) async throws -> EKReminder {
        guard await YankPermissions.shared.requestReminders(openSettingsIfDenied: false) else {
            throw YankPlanError("Allow Reminders access in System Settings.")
        }
        try Task.checkCancellation()
        guard SettingsManager.shared.isToolEnabled(.reminders),
              let list = store.defaultCalendarForNewReminders() else {
            throw YankPlanError("Could not find a default reminders list.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = title
        reminder.dueDateComponents = dueDate.map {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            return calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: $0)
        }
        try store.save(reminder, commit: true)
        return reminder
    }

    func addEvent(title: String, start: Date, end: Date?) async throws -> YankUndoStep {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw YankPlanError("The event needs a title.") }
        if let end, end <= start { throw YankPlanError("The event must end after it starts.") }
        guard await YankPermissions.shared.requestCalendar() else {
            throw YankPlanError("Allow Calendar access in System Settings.")
        }
        try Task.checkCancellation()
        guard SettingsManager.shared.isToolEnabled(.calendar),
              let calendar = store.defaultCalendarForNewEvents else {
            throw YankPlanError("Could not find a default calendar.")
        }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = name
        event.startDate = start
        event.endDate = end ?? start.addingTimeInterval(Self.defaultEventLength)
        try store.save(event, span: .thisEvent, commit: true)
        guard let identifier = event.eventIdentifier else {
            throw YankPlanError("Could not save the event.")
        }
        return YankUndoStep {
            guard let current = self.store.event(withIdentifier: identifier) else {
                throw YankPlanError("Could not find the event to undo its creation.")
            }
            guard current.title == name, current.startDate == start else {
                throw YankPlanError("The event has changed since Yank created it.")
            }
            try self.store.remove(current, span: .thisEvent, commit: true)
        }
    }

    func upcomingText(limit: Int) async throws -> String {
        let capped = try Self.cappedLimit(limit)
        guard await YankPermissions.shared.requestCalendar() else {
            throw YankPlanError("Allow Calendar access in System Settings.")
        }
        try Task.checkCancellation()
        let now = Date()
        guard let horizon = Calendar.current.date(byAdding: .day, value: Self.upcomingHorizonDays, to: now) else {
            throw YankPlanError("Could not list events.")
        }
        let predicate = store.predicateForEvents(withStart: now, end: horizon, calendars: nil)
        let lines = store.events(matching: predicate)
            .sorted { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
            .prefix(capped)
            .map { event in
                let title = event.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled event"
                guard let start = event.startDate else { return title }
                return "\(title) · \(Self.dateLabel(start))"
            }
        return lines.isEmpty ? "No upcoming events." : lines.joined(separator: "\n")
    }

    func remindersText(limit: Int) async throws -> String {
        let capped = try Self.cappedLimit(limit)
        guard await YankPermissions.shared.requestReminders(openSettingsIfDenied: false) else {
            throw YankPlanError("Allow Reminders access in System Settings.")
        }
        try Task.checkCancellation()
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let rows: [(String, Date?)] = try await withCheckedThrowingContinuation { continuation in
            let gate = OSAllocatedUnfairLock(initialState: false)
            store.fetchReminders(matching: predicate) { reminders in
                let lines = (reminders ?? []).map { reminder -> (String, Date?) in
                    let title = reminder.title ?? ""
                    let due = reminder.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                    return (title.isEmpty ? "Untitled reminder" : title, due)
                }
                let first = gate.withLock { resumed -> Bool in
                    if resumed { return false }
                    resumed = true
                    return true
                }
                guard first else { return }
                continuation.resume(returning: lines)
            }
        }
        let lines = rows.sorted { lhs, rhs in
            switch (lhs.1, rhs.1) {
            case let (left?, right?): return left == right
                ? lhs.0.localizedStandardCompare(rhs.0) == .orderedAscending : left < right
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.0.localizedStandardCompare(rhs.0) == .orderedAscending
            }
        }.prefix(capped).map { title, due in
            due.map { "\(title) · \(Self.dateLabel($0))" } ?? title
        }
        return lines.isEmpty ? "No reminders are waiting." : lines.joined(separator: "\n")
    }

    static func cappedLimit(_ limit: Int) throws -> Int {
        guard (1...maximumListed).contains(limit) else {
            throw YankPlanError("Choose a whole number from 1 to \(maximumListed).")
        }
        return limit
    }

    var canReadCalendar: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    func meetingTitles(in interval: DateInterval) -> [String] {
        guard canReadCalendar else { return [] }
        let events = store.events(matching: store.predicateForEvents(
            withStart: interval.start, end: interval.end, calendars: nil
        ))
        return events.filter { event in
            !event.isAllDay && (event.hasAttendees || Self.meetingURL(for: event).map(Self.isMeetingURL) == true)
        }.sorted { ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture) }
            .prefix(AgentCard.maxRows)
            .compactMap { event in
                guard let start = event.startDate, let title = event.title else { return nil }
                return "\(start.formatted(.iso8601)) · \(title)"
            }
    }

    actor MeetingSearch {
        private lazy var store = EKEventStore()

        func results(now: Date) -> [LauncherIntegration.Result] {
            guard !Task.isCancelled else { return [] }
            return LauncherEventKit.meetings(in: store, now: now)
        }
    }

    private nonisolated static func meetings(in store: EKEventStore, now: Date) -> [LauncherIntegration.Result] {
        let calendar = Calendar.current
        guard let today = calendar.dateInterval(of: .day, for: now),
              let tomorrow = calendar.dateInterval(of: .day, for: today.end) else { return [] }
        let predicate = store.predicateForEvents(withStart: today.start, end: tomorrow.end, calendars: nil)
        let events = store.events(matching: predicate).compactMap { event in
            event.startDate.map { (event: event, start: $0) }
        }.sorted { left, right in
            if left.event.isAllDay != right.event.isAllDay { return !left.event.isAllDay }
            return left.start < right.start
        }
        let firstTomorrow = events.first { $0.start >= tomorrow.start && $0.start < tomorrow.end }
        let upcoming = events.filter { event, start in
            event === firstTomorrow?.event || (start < today.end &&
                (event.isAllDay ? (event.endDate ?? start) > today.start : start >= now))
        }
        let relative = RelativeDateTimeFormatter()
        return upcoming.map { event, start in
            let isTomorrow = start >= tomorrow.start
            let time = if event.isAllDay {
                isTomorrow ? "Tomorrow, all day" : "All day"
            } else if isTomorrow {
                "Tomorrow \(Self.timeLabel(start))"
            } else {
                "\(Self.timeLabel(start)) · \(relative.localizedString(for: start, relativeTo: now))"
            }
            let title = event.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled event"
            let url = Self.meetingURL(for: event) ?? Self.calendarURL(for: event)
            return LauncherIntegration.calendar.result(
                id: "\(event.calendarItemIdentifier)/\(start.timeIntervalSinceReferenceDate)",
                title: "\(title) · \(time)", subtitle: event.calendar?.title, symbol: "calendar", action: .open
            ) {
                guard EKEventStore.authorizationStatus(for: .event) == .fullAccess, let url else { return false }
                return NSWorkspace.shared.open(url)
            }
        }
    }

    private static func dateLabel(_ date: Date) -> String {
        let calendar = Calendar.current
        let day = if calendar.isDateInToday(date) {
            "Today"
        } else if calendar.isDateInTomorrow(date) {
            "Tomorrow"
        } else {
            date.formatted(date: .abbreviated, time: .omitted)
        }
        return "\(day) \(timeLabel(date))"
    }

    private nonisolated static func timeLabel(_ date: Date) -> String {
        var locale = Locale.Components(locale: .current)
        locale.hourCycle = .zeroToTwentyThree
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(components: locale)))
    }

    private nonisolated static func meetingURL(for event: EKEvent) -> URL? {
        let fieldURL = event.url.flatMap { httpsHost(for: $0) == nil ? nil : $0 }
        if let fieldURL, isMeetingURL(fieldURL) { return fieldURL }
        for field in [event.location, event.notes].compactMap({ $0 }) {
            let matches = linkDetector?.matches(in: field, range: NSRange(field.startIndex..., in: field)) ?? []
            for match in matches {
                let address = (field as NSString).substring(with: match.range)
                if address.lowercased().hasPrefix("https://"), let url = match.url, isMeetingURL(url) { return url }
            }
        }
        return fieldURL
    }

    private nonisolated static func isMeetingURL(_ url: URL) -> Bool {
        guard let host = httpsHost(for: url) else { return false }
        return meetingHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    private nonisolated static func httpsHost(for url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }

    private nonisolated static func calendarURL(for event: EKEvent) -> URL? {
        var url = URLComponents()
        url.scheme = "ical"
        // Calendar’s occurrence links use the original UTC date and local item ID.
        if event.hasRecurrenceRules, !event.isDetached, let occurrence = event.occurrenceDate {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = ISO8601DateFormatter.Options.withInternetDateTime
                .subtracting([.withDashSeparatorInDate, .withColonSeparatorInTime])
            url.host = "occurrence"
            url.path = "/\(formatter.string(from: occurrence))/\(event.calendarItemIdentifier)"
        } else {
            url.host = "ekevent"
            url.path = "/\(event.eventIdentifier ?? event.calendarItemIdentifier)"
        }
        url.query = "method=show&options=more"
        return url.url
    }
}
