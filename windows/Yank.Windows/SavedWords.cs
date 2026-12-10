// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;

namespace Yank.Windows;

/// <summary>The words under a saved item's name, the same as on the Mac and the iPhone (Shared/SavedRowWords.swift).</summary>
internal static class SavedWords
{
    private const long MillisecondsPerMinute = 60_000;
    private const string DayFormat = "d MMM";
    private const string WeekdayFormat = "ddd";
    private const string Separator = " · ";

    /// <summary>A due day this close after the meeting is shown as a weekday; a later one as a date.</summary>
    private const int WeekdayWindowDays = 6;

    /// <summary>The words beside a row: "note", "saved 7 Nov · 8 min", "meeting · 38 min", or a file's size. <paramref name="pageMinutes"/> is how long a page takes to read, when known.</summary>
    public static string Detail(SavedRecord record, int? pageMinutes) => record.Kind switch
    {
        SavedRecord.KindNote => "note",
        SavedRecord.KindPage => PageDetail(record, pageMinutes),
        SavedRecord.KindMeeting => MeetingDetail(record),
        SavedRecord.KindFile => record.Size is long size ? FileSizes.Format(size) : "",
        SavedRecord.KindVoice => VoiceDetail(record),
        _ => "",
    };

    private static string VoiceDetail(SavedRecord record)
    {
        var length = TimeSpan.FromMilliseconds(record.DurationMs);
        return "voice memo" + Separator + ((int)length.TotalMinutes).ToString(CultureInfo.InvariantCulture) + ":" + length.Seconds.ToString("00", CultureInfo.InvariantCulture);
    }

    /// <summary>The words beside a to-do of <paramref name="meeting"/>: who owns it and the day it is due, such as "You · Fri", or "You · 19 Dec" when the day is not within a week after the meeting. Empty when it has neither.</summary>
    public static string Detail(SavedTodo todo, SavedRecord meeting)
    {
        var parts = new List<string>(2);
        if (todo.Owner is { Length: > 0 } owner)
        {
            parts.Add(owner);
        }

        if (todo.Due is long due)
        {
            parts.Add(DueWords(due, meeting.StartedAt ?? meeting.CreatedAt));
        }

        return string.Join(Separator, parts);
    }

    private static string DueWords(long dueMilliseconds, long meetingMilliseconds)
    {
        var due = DateTimeOffset.FromUnixTimeMilliseconds(dueMilliseconds).LocalDateTime;
        var meeting = DateTimeOffset.FromUnixTimeMilliseconds(meetingMilliseconds).LocalDateTime;
        var daysAfter = (due.Date - meeting.Date).Days;
        return due.ToString(daysAfter is >= 0 and <= WeekdayWindowDays ? WeekdayFormat : DayFormat, GregorianCulture());
    }

    /// <summary>The person's language with the Gregorian calendar, so a due day reads as the date it was written in whatever calendar the computer shows.</summary>
    private static CultureInfo GregorianCulture()
    {
        var culture = (CultureInfo)CultureInfo.CurrentCulture.Clone();
        if (culture.DateTimeFormat.Calendar is GregorianCalendar)
        {
            return culture;
        }

        if (culture.OptionalCalendars.OfType<GregorianCalendar>().FirstOrDefault() is not { } gregorian)
        {
            return CultureInfo.InvariantCulture;
        }

        culture.DateTimeFormat.Calendar = gregorian;
        return culture;
    }

    /// <summary>A meeting's notes as plain text, for copying.</summary>
    public static string NotesText(SavedRecord record)
    {
        var parts = new List<string>(3);
        if (record.Summary.Length > 0)
        {
            parts.Add("Summary\n" + record.Summary);
        }

        if (record.Decisions.Count > 0)
        {
            parts.Add("Decisions\n" + string.Join("\n", record.Decisions.Select(static decision => "- " + decision)));
        }

        if (record.Todos.Count > 0)
        {
            parts.Add("To-dos\n" + string.Join("\n", record.Todos.Select(todo => Detail(todo, record) is { Length: > 0 } detail ? "- " + todo.Text + " (" + detail + ")" : "- " + todo.Text)));
        }

        return string.Join("\n\n", parts);
    }

    private static string PageDetail(SavedRecord record, int? pageMinutes)
    {
        var saved = "saved " + Day(record.CreatedAt);
        return pageMinutes is int minutes ? saved + Separator + minutes.ToString(CultureInfo.InvariantCulture) + " min" : saved;
    }

    private static string MeetingDetail(SavedRecord record)
    {
        if (record.StartedAt is not long started)
        {
            return "meeting";
        }

        return MeetingMinutes(record) is int minutes
            ? "meeting" + Separator + minutes.ToString(CultureInfo.InvariantCulture) + " min"
            : "meeting" + Separator + Day(started);
    }

    /// <summary>How long a meeting ran, in whole minutes and at least one, or null while it has no start or end.</summary>
    public static int? MeetingMinutes(SavedRecord record) =>
        record.StartedAt is long started && record.EndedAt is long ended ? Math.Max(1, (int)((ended - started) / MillisecondsPerMinute)) : null;

    private static string Day(long milliseconds) =>
        DateTimeOffset.FromUnixTimeMilliseconds(milliseconds).LocalDateTime.ToString(DayFormat, CultureInfo.CurrentCulture);
}
