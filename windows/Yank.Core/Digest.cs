// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>An agent run that ended or stalled in the last day: the notice's own title and when it was written.</summary>
public sealed record DigestRun(string Title, long At);

/// <summary>A meeting with to-dos still open for the person: its name, when it began, and the open to-dos.</summary>
public sealed record DigestMeeting(string Name, long When, IReadOnlyList<string> Todos);

/// <summary>Why a saved item comes back: it shares something with what was copied today, or it was saved a day or a week ago and never opened.</summary>
public enum ResurfaceReason
{
    Related,
    Day,
    Week,
}

public sealed record DigestSaved(string Id, string Name, string Kind, ResurfaceReason Reason);

public sealed record DigestCard(IReadOnlyList<DigestRun> Runs, IReadOnlyList<DigestMeeting> Meetings, IReadOnlyList<DigestSaved> Resurfaced)
{
    public bool IsEmpty => Runs.Count == 0 && Meetings.Count == 0 && Resurfaced.Count == 0;
}

/// <summary>
/// Builds the daily digest on this computer from what has synced: agent runs that ended in the last day (the keep-awake notices
/// every device writes), meeting to-dos still open for the person, and up to three saved items that come back: the ones related to what
/// was copied today, and the ones saved one day and one week ago that were never opened or dismissed. Nothing leaves the computer.
/// </summary>
public static class DigestBuilder
{
    private const int MaxRuns = 5;
    private const int MaxMeetings = 3;
    private const int MaxResurfaced = 3;
    private const int DayAfterSaving = 1;
    private const int WeekAfterSaving = 7;
    private const int MinSharedTitleWords = 3;
    private const int MinTitleWordLength = 3;
    private const string WebPrefix = "www.";
    private const string OwnerYou = "you";
    private const string UntitledRun = "Agent run";
    private const string StateKey = "state";
    private static readonly TimeSpan Day = TimeSpan.FromDays(1);

    public static DigestCard Build(IReadOnlyList<Notice> notices, IReadOnlyList<SavedRecord> saved, IReadOnlyList<string> copiedToday, long nowMs)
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
        return new DigestCard(runs, meetings, Resurfaced(live, copiedToday, nowMs));
    }

    private static DigestSaved[] Resurfaced(IReadOnlyList<SavedRecord> live, IReadOnlyList<string> copiedToday, long nowMs)
    {
        var today = DateTimeOffset.FromUnixTimeMilliseconds(nowMs).ToLocalTime().Date;
        var copiedHosts = copiedToday.Select(HostOf).OfType<string>().ToHashSet(StringComparer.OrdinalIgnoreCase);
        var copiedWords = copiedToday.SelectMany(Words).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var due = new List<(ResurfaceReason Reason, SavedRecord Record)>();
        foreach (var record in live)
        {
            if (!CanResurface(record))
            {
                continue;
            }

            var daysSince = (today - DateTimeOffset.FromUnixTimeMilliseconds(record.CreatedAt).ToLocalTime().Date).Days;
            if ((record.Address is { } address && HostOf(address) is { } host && copiedHosts.Contains(host))
                || Words(record.DisplayName).Count(copiedWords.Contains) >= MinSharedTitleWords)
            {
                due.Add((ResurfaceReason.Related, record));
            }
            else if (daysSince == DayAfterSaving)
            {
                due.Add((ResurfaceReason.Day, record));
            }
            else if (daysSince == WeekAfterSaving)
            {
                due.Add((ResurfaceReason.Week, record));
            }
        }

        return due
            .OrderBy(static pair => pair.Reason)
            .ThenByDescending(static pair => pair.Record.CreatedAt)
            .Take(MaxResurfaced)
            .Select(static pair => new DigestSaved(pair.Record.Id, pair.Record.DisplayName, pair.Record.Kind, pair.Reason))
            .ToArray();
    }

    private static bool CanResurface(SavedRecord record) =>
        record.OpenedAt is null
        && record.DismissedAt is null
        && (record.Kind is SavedRecord.KindNote or SavedRecord.KindPage or SavedRecord.KindVoice || (record.Kind == SavedRecord.KindFile && record.IsKept));

    private static string? HostOf(string text)
    {
        var trimmed = text.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || uri.Host.Length == 0)
        {
            return null;
        }

        return uri.Host.StartsWith(WebPrefix, StringComparison.OrdinalIgnoreCase) ? uri.Host[WebPrefix.Length..] : uri.Host;
    }

    private static IReadOnlyList<string> Words(string text)
    {
        var words = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var start = -1;
        for (var index = 0; index <= text.Length; index++)
        {
            var inWord = index < text.Length && char.IsLetterOrDigit(text[index]);
            if (inWord && start < 0)
            {
                start = index;
            }
            else if (!inWord && start >= 0)
            {
                if (index - start >= MinTitleWordLength)
                {
                    words.Add(text[start..index].ToLowerInvariant());
                }

                start = -1;
            }
        }

        return [.. words];
    }
}
