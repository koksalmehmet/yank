// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import EventKit

/// Calendar events around now, so a meeting can be named after the one that is on. The calendar is only read
/// when the person asks for it.
struct IOSMeetingCalendar {
    struct Event: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let start: Date
        let end: Date
    }

    private static let lookBehind: TimeInterval = 30 * 60
    private static let lookAhead: TimeInterval = 4 * 60 * 60

    /// Events that are on or start within a few hours, nearest first. Empty when the person has not allowed it.
    static func nearbyEvents(now: Date = Date()) async -> [Event] {
        let store = EKEventStore()
        let allowed: Bool
        do {
            allowed = try await store.requestFullAccessToEvents()
        } catch {
            clipStoreLog.error("Could not ask for calendar access.")
            return []
        }
        guard allowed else { return [] }
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-lookBehind), end: now.addingTimeInterval(lookAhead), calendars: nil
        )
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && !($0.title ?? "").isEmpty }
            .sorted { abs($0.startDate.timeIntervalSince(now)) < abs($1.startDate.timeIntervalSince(now)) }
            .map { Event(id: $0.eventIdentifier ?? UUID().uuidString, title: $0.title ?? "", start: $0.startDate, end: $0.endDate) }
    }
}
