// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>A meeting to-do that is not ticked.</summary>
public sealed record DigestTodo(string MeetingName, string Text);

/// <summary>The morning card. <see cref="Overnight"/> holds one line for each agent run that ended in the last day.</summary>
public sealed record DigestCard(IReadOnlyList<string> Overnight, IReadOnlyList<DigestTodo> Todos, IReadOnlyList<string> Recent)
{
    public bool IsEmpty => Overnight.Count == 0 && Todos.Count == 0 && Recent.Count == 0;
}

/// <summary>
/// Builds the daily digest on this computer from what has synced: agent runs that ended in the last day (the keep-awake notices
/// every device writes), meeting to-dos still open, and a few things saved in the last day. Nothing leaves the computer.
/// </summary>
public static class DigestBuilder
{
    private const int MaxOvernight = 5;
    private const int MaxTodos = 8;
    private const int MaxRecent = 3;
    private static readonly TimeSpan Day = TimeSpan.FromDays(1);

    public static DigestCard Build(IReadOnlyList<Notice> notices, IReadOnlyList<SavedRecord> saved, long nowMs)
    {
        var since = nowMs - (long)Day.TotalMilliseconds;
        var overnight = notices
            .Where(notice => notice.Type == Notice.KeepAwake && notice.CreatedAt >= since)
            .OrderByDescending(static notice => notice.CreatedAt)
            .Select(OvernightLine)
            .OfType<string>()
            .Take(MaxOvernight)
            .ToArray();
        var live = saved.Where(static record => !record.IsDeleted).ToArray();
        var todos = live
            .Where(static record => record.Kind == SavedRecord.KindMeeting)
            .OrderByDescending(static record => record.CreatedAt)
            .SelectMany(static meeting => meeting.Todos.Where(static todo => !todo.Done).Select(todo => new DigestTodo(meeting.DisplayName, todo.Text)))
            .Take(MaxTodos)
            .ToArray();
        var recent = live
            .Where(record => record.CreatedAt >= since && record.Kind != SavedRecord.KindMeeting && !record.IsFileClip)
            .OrderByDescending(static record => record.CreatedAt)
            .Take(MaxRecent)
            .Select(static record => record.DisplayName)
            .ToArray();
        return new DigestCard(overnight, todos, recent);
    }

    private static string? OvernightLine(Notice notice)
    {
        var agent = notice.Detail?["agent"] is JsonValue name && name.TryGetValue(out string? agentName) ? agentName : null;
        var state = notice.Detail?["state"] is JsonValue kind && kind.TryGetValue(out string? stateName) ? stateName : null;
        if (string.IsNullOrWhiteSpace(agent) || state is not ("finished" or "stalled" or "failed"))
        {
            return notice.Title;
        }

        return notice.Detail?["endedAt"] is JsonValue endedValue && endedValue.TryGetValue(out long ended)
            ? agent + " " + state + " at " + DateTimeOffset.FromUnixTimeMilliseconds(ended).LocalDateTime.ToString("t", CultureInfo.CurrentCulture)
            : agent + " " + state;
    }
}
