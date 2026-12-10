// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

/// The morning card at the top of the panel: agent runs that finished or stalled in the last day, and the
/// meeting to-dos still open for you. It is built on this Mac from what has synced, at the time the person picked.
nonisolated enum DailyDigest {
    static let provider = "digest"
    static let heading = "This morning"
    static let dismiss = LauncherCommand.Action(id: "dismissSavedReminder", title: "Dismiss")

    /// What a digest row points at.
    enum Target: Equatable {
        case agentRun(UUID)
        case meeting(UUID)
        case saved(UUID)
    }

    private static let lastDay: TimeInterval = 24 * 60 * 60
    private static let minutesPerHour = 60
    private static let maxMeetings = 3
    private static let agentPrefix = "agent:"
    private static let meetingPrefix = "meeting:"
    private static let savedPrefix = "saved:"
    private static let ownerYou = "you"

    static func target(of id: LauncherCommand.ID) -> Target? {
        guard id.provider == provider else { return nil }
        if id.name.hasPrefix(agentPrefix) { return UUID(uuidString: String(id.name.dropFirst(agentPrefix.count))).map(Target.agentRun) }
        if id.name.hasPrefix(meetingPrefix) { return UUID(uuidString: String(id.name.dropFirst(meetingPrefix.count))).map(Target.meeting) }
        if id.name.hasPrefix(savedPrefix) { return UUID(uuidString: String(id.name.dropFirst(savedPrefix.count))).map(Target.saved) }
        return nil
    }

    /// Whether the digest is on and its time of day has come today.
    static func isDue(_ setting: DigestSetting, now: Date, calendar: Calendar = .current) -> Bool {
        guard setting.enabled else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        return (parts.hour ?? 0) * minutesPerHour + (parts.minute ?? 0) >= setting.minutes
    }

    /// The rows, in the order they are shown: agent runs, newest first, then meetings.
    static func items(setting: DigestSetting, now: Date, notices: [NoticeEntry], records: [SavedRecord],
                      resurfaced: [SavedResurfacing.Entry]) -> [LauncherItem] {
        guard isDue(setting, now: now) else { return [] }
        let saved = resurfaced.map { entry in
            let command = LauncherCommand(
                id: .init(provider: provider, name: savedPrefix + entry.id.uuidString),
                title: entry.record.name, subtitle: entry.related ? "Related" : nil,
                keywords: [], defaultAction: .open, otherActions: [dismiss]
            )
            return LauncherItem(command: command, icon: .symbol(entry.record.kind?.symbol ?? "bookmark"))
        }
        return agentRows(from: notices, now: now) + meetingRows(from: records) + saved
    }

    private static func agentRows(from entries: [NoticeEntry], now: Date) -> [LauncherItem] {
        let since = now.addingTimeInterval(-lastDay)
        let runs = entries.compactMap { entry -> (notice: Notice, state: String)? in
            guard case let .live(notice) = entry, notice.kind == .keepAwake, notice.createdAt > since,
                  case let .object(detail)? = notice.detail, case let .string(state)? = detail["state"] else { return nil }
            return (notice, state)
        }.sorted { $0.notice.createdAt > $1.notice.createdAt }
        return runs.map { run in
            let command = LauncherCommand(
                id: .init(provider: provider, name: agentPrefix + run.notice.id.uuidString),
                title: run.notice.title ?? "Agent run",
                subtitle: run.notice.createdAt.formatted(.dateTime.hour().minute()),
                keywords: [], defaultAction: .open, otherActions: []
            )
            return LauncherItem(command: command, icon: .symbol(run.state == "finished" ? "checkmark.circle" : "exclamationmark.triangle"))
        }
    }

    private static func meetingRows(from records: [SavedRecord]) -> [LauncherItem] {
        let meetings = records.filter { $0.kind == .meeting && !$0.isDeleted }
            .sorted { ($0.startedAt ?? $0.createdAt) > ($1.startedAt ?? $1.createdAt) }
        var rows: [LauncherItem] = []
        for meeting in meetings {
            let open = meeting.todos.filter { todo in
                !todo.done && (todo.owner.map { $0.lowercased() == ownerYou } ?? true)
            }
            guard !open.isEmpty else { continue }
            let noun = open.count == 1 ? "open to-do" : "open to-dos"
            let command = LauncherCommand(
                id: .init(provider: provider, name: meetingPrefix + meeting.id.uuidString),
                title: "\(open.count) \(noun) for you from \(meeting.name.isEmpty ? "a meeting" : meeting.name)",
                subtitle: (meeting.startedAt ?? meeting.createdAt).formatted(.dateTime.weekday(.abbreviated)),
                keywords: [], defaultAction: .open, otherActions: []
            )
            rows.append(LauncherItem(command: command, icon: .symbol("person.2")))
            if rows.count == maxMeetings { break }
        }
        return rows
    }
}
