// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import UserNotifications

/// The morning card: agent runs that finished or stalled in the last day, open to-dos from meetings, and a few
/// saved things to come back to. It is built on this phone from the Saved records and notices it already has.
struct IOSDailyDigest: Equatable, Sendable {
    private static let maxTodoNames = 2
    static let secondsPerDay: TimeInterval = 24 * 60 * 60
    private static let minutesPerHour = 60

    let finishedRuns: Int
    let stalledRuns: Int
    let openTodos: [String]
    let revisit: [SavedResurfacing.Entry]

    var isEmpty: Bool { finishedRuns == 0 && stalledRuns == 0 && openTodos.isEmpty && revisit.isEmpty }

    static func build(records: [SavedRecord], notices: [NoticeEntry], clips: [ClipboardItem], now: Date) -> IOSDailyDigest {
        let since = now.addingTimeInterval(-secondsPerDay)
        var finished = 0
        var stalled = 0
        for case .live(let notice) in notices where notice.kind == .keepAwake && notice.createdAt >= since {
            guard notice.createdAt <= now, case .object(let detail)? = notice.detail,
                  case .string(let state)? = detail["state"] else { continue }
            switch state {
            case "finished": finished += 1
            case "stalled", "failed": stalled += 1
            default: break
            }
        }
        let live = records.filter { !$0.isDeleted }
        let todos = live.filter { $0.kind == .meeting }.flatMap(\.todos).filter { !$0.done }.map(\.text)
        let revisit = SavedResurfacing.entries(records: live, clips: clips, now: now)
        return IOSDailyDigest(finishedRuns: finished, stalledRuns: stalled, openTodos: todos, revisit: revisit)
    }

    var body: String {
        (lines + revisit.map { $0.related ? "Related: \($0.record.name)" : "Come back to \($0.record.name)" })
            .joined(separator: ". ")
    }

    /// One short sentence per thing worth knowing.
    var lines: [String] {
        var parts: [String] = []
        if finishedRuns > 0 { parts.append(finishedRuns == 1 ? "1 agent run finished" : "\(finishedRuns) agent runs finished") }
        if stalledRuns > 0 { parts.append(stalledRuns == 1 ? "1 agent run stalled" : "\(stalledRuns) agent runs stalled") }
        if !openTodos.isEmpty {
            let names = openTodos.prefix(Self.maxTodoNames).joined(separator: ", ")
            parts.append(openTodos.count == 1 ? "To do: \(names)" : "\(openTodos.count) to-dos open, including \(names)")
        }
        return parts
    }
}

@MainActor
struct IOSDigestScheduler {
    private static let requestPrefix = "yank.dailyDigest"
    private static let daysAhead = 9
    private static let minutesPerHour = 60
    private static let lockedBody = "Your morning card is ready."

    let saved: IOSSavedStore
    let notices: IOSNoticeStore
    let settings: IOSSettings
    let history: ClipStore

    /// Asks for permission to notify, once, when the person turns the card on. Returns whether it is allowed.
    static func requestPermission() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            clipStoreLog.error("Could not ask for notification permission for the daily card.")
            return false
        }
    }

    func refresh(now: Date = Date()) async {
        let center = UNUserNotificationCenter.current()
        let setting = settings.syncedFields.digest
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Self.requestPrefix) }
        if Task.isCancelled { return }
        center.removePendingNotificationRequests(withIdentifiers: pending)
        guard setting.enabled else { return }
        let allowed = await center.notificationSettings().authorizationStatus
        guard allowed == .authorized || allowed == .provisional else { return }
        do {
            try saved.loadIfNeeded()
            try notices.loadIfNeeded()
        } catch {
            clipStoreLog.error("Could not read what the daily card is built from.")
            return
        }
        let calendar = Calendar.current
        for day in 0..<Self.daysAhead {
            if Task.isCancelled { return }
            guard let date = calendar.date(byAdding: .day, value: day, to: calendar.startOfDay(for: now)),
                  let due = calendar.date(bySettingHour: setting.minutes / Self.minutesPerHour,
                                          minute: setting.minutes % Self.minutesPerHour, second: 0, of: date),
                  due > now else { continue }
            let digest = IOSDailyDigest.build(records: saved.savedForSync, notices: notices.noticesForSync,
                                              clips: history.items, now: due)
            guard !digest.isEmpty else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Yank"
            content.body = settings.appLockEnabled ? Self.lockedBody : digest.body
            let time = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            let request = UNNotificationRequest(
                identifier: "\(Self.requestPrefix).\(Int(due.timeIntervalSince1970))", content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: time, repeats: false)
            )
            do {
                try await center.add(request)
            } catch {
                clipStoreLog.error("Could not schedule the daily card.")
            }
        }
    }
}
