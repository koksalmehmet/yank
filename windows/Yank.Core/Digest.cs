// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>An agent run that ended or stalled in the last day: the notice's own title and when it was written.</summary>
public sealed record DigestRun(string Title, long At);

/// <summary>A meeting with to-dos still open for the person: its name, when it began, and the open to-dos.</summary>
public sealed record DigestMeeting(string Name, long When, IReadOnlyList<string> Todos);

/// <summary>The morning card: agent runs that ended in the last day, meetings with open to-dos, and what was saved in the last day.</summary>
public sealed record DigestCard(IReadOnlyList<DigestRun> Runs, IReadOnlyList<DigestMeeting> Meetings, IReadOnlyList<string> Recent)
{
    public bool IsEmpty => Runs.Count == 0 && Meetings.Count == 0 && Recent.Count == 0;
}

/// <summary>
/// Builds the daily digest on this computer from what has synced: agent runs that ended in the last day (the keep-awake notices
/// every device writes), meeting to-dos still open for the person, and a few things saved in the last day. Nothing leaves the computer.
/// </summary>
public static class DigestBuilder
{
    private const int MaxRuns = 5;
    private const int MaxMeetings = 3;
    private const int MaxRecent = 3;
    private const string OwnerYou = "you";
    private const string UntitledRun = "Agent run";
    private const string StateKey = "state";
    private static readonly TimeSpan Day = TimeSpan.FromDays(1);

    public static DigestCard Build(IReadOnlyList<Notice> notices, IReadOnlyList<SavedRecord> saved, long nowMs)
    {
        var since = nowMs - (long)Day.TotalMilliseconds;
        var runs = notices
            .Where(notice => notice.Type == Notice.KeepAwake && notice.CreatedAt >= since && notice.Detail?[StateKey] is JsonValue state && state.TryGetValue<string>(out _))
            .OrderByDescending(static notice => notice.CreatedAt)
            .Take(MaxRuns)
            .Select(static notice => new DigestRun(notice.Title ?? UntitledRun, notice.CreatedAt))
            .ToArray();
        var live = saved.Where(static record => !record.IsDeleted).ToArray();
        var meetings = live
            .Where(static record => record.Kind == SavedRecord.KindMeeting)
            .OrderByDescending(static record => record.StartedAt ?? record.CreatedAt)
            .Select(static meeting => new DigestMeeting(
                meeting.DisplayName,
                meeting.StartedAt ?? meeting.CreatedAt,
                meeting.Todos.Where(static todo => !todo.Done && (todo.Owner is null || string.Equals(todo.Owner, OwnerYou, StringComparison.OrdinalIgnoreCase))).Select(static todo => todo.Text).ToArray()))
            .Where(static meeting => meeting.Todos.Count > 0)
            .Take(MaxMeetings)
            .ToArray();
        var recent = live
            .Where(record => record.CreatedAt >= since && record.Kind != SavedRecord.KindMeeting && !record.IsFileClip)
            .OrderByDescending(static record => record.CreatedAt)
            .Take(MaxRecent)
            .Select(static record => record.DisplayName)
            .ToArray();
        return new DigestCard(runs, meetings, recent);
    }
}
