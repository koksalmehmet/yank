// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text.RegularExpressions;
using Yank.Core;

namespace Yank.Windows;

internal sealed class Library
{
    public required IReadOnlyList<ClipSummary> Clips { get; init; }
    public required IReadOnlyList<SnippetRecord> Snippets { get; init; }
    public required IReadOnlyList<SavedRecord> Items { get; init; }
    public required IReadOnlyList<IndexedApp> Apps { get; init; }
    public required IReadOnlyList<IndexedFile> Files { get; init; }
    public required IReadOnlyDictionary<string, UsageRecord> Usage { get; init; }
    public required IReadOnlyDictionary<string, string> DeviceNames { get; init; }
    public required string LocalDevice { get; init; }

    /// <summary>The agent the person chose to ask, or empty when none is chosen.</summary>
    public string AskAgent { get; init; } = "";

    /// <summary>How many coding agents are running, for the Keep awake row. Zero when none is or it is not known yet.</summary>
    public int AgentSessions { get; init; }

    /// <summary>How many minutes each saved page takes to read, by the item's id, for the pages measured so far.</summary>
    public IReadOnlyDictionary<string, int> PageMinutes { get; init; } = new Dictionary<string, int>();

    /// <summary>The morning digest while it has not been dismissed, or null.</summary>
    public DigestCard? Digest { get; init; }

    public bool MeetingRunning { get; init; }

    public bool VoiceMemoRunning { get; init; }
}

internal static class SavedText
{
    public const string QueryBlank = "{query}";

    public static bool HasQueryBlank(string body) => body.Contains(QueryBlank, StringComparison.Ordinal);

    /// A link is one word with a scheme and "://" that forms an address. Anything else is text.
    public static SavedKind KindOf(string content)
    {
        var trimmed = content.Trim();
        var isAddress = trimmed.Contains("://", StringComparison.Ordinal)
            && !trimmed.Any(char.IsWhiteSpace)
            && Uri.TryCreate(trimmed.Replace(QueryBlank, "query", StringComparison.Ordinal), UriKind.Absolute, out _);
        return isAddress ? SavedKind.Link : SavedKind.Text;
    }

    /// A link always opens. Text items written before links existed that hold a web address with a blank open too.
    public static bool Opens(SnippetRecord item) =>
        item.Kind == SavedKind.Link || (HasQueryBlank(item.Body) && IsWebAddress(item.Body));

    public static bool IsWebAddress(string text) =>
        text.StartsWith("https://", StringComparison.OrdinalIgnoreCase) || text.StartsWith("http://", StringComparison.OrdinalIgnoreCase);

    public static string Fill(string body, string query, bool forAddress) =>
        body.Replace(QueryBlank, forAddress ? Uri.EscapeDataString(query) : query, StringComparison.Ordinal);
}

internal static class PanelSearch
{
    private const string OtherDevice = "Another device";

    public const string SectionRecent = "Recent";
    public const string SectionSaved = "Saved";
    public const string SectionMorning = "This morning";
    private const string MeetingCommandId = "meeting";
    private const string LiveMeetingTitle = "Show live transcript";
    private const string VoiceMemoCommandId = "voiceMemo";
    private const string StopVoiceMemoTitle = "Stop voice memo";
    public const string SectionAppsAndFiles = "Apps and files";
    public const string SectionKeepAwake = "Keep awake";
    public const string SectionCommands = "Commands";

    private const int SearchableNoteCharacters = 2000;
    private const int ShortHexDigits = 3;
    private const int SecondsPerMinute = 60;
    private const int SecondsPerHour = 3600;
    private const int SecondsPerDay = 86_400;
    private const long MillisecondsThreshold = 10_000_000_000;

    private static readonly Regex HexColour = new(@"^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$", RegexOptions.CultureInvariant);
    private static readonly Regex ShellLine = new(@"^(?:\$ )?(?:git|npm|npx|pnpm|yarn|dotnet|cargo|go|docker|kubectl|ssh|cd|ls|sudo|curl|brew|pip|python|node)\s", RegexOptions.CultureInvariant);

    public static IReadOnlyList<Entry> Query(Library library, string text)
    {
        var query = text.Trim();
        return query.Length == 0 ? Empty(library) : Mixed(library, query);
    }

    private static IReadOnlyList<Entry> Mixed(Library library, string query)
    {
        var pool = Pool(library);
        var ranked = Ranking.Order(query, pool.Select(Rank).ToList());
        var byId = IndexById(pool);
        var entries = ranked.Select(item => byId[item.Id]).ToList();
        ApplyKeyword(library, query, entries);

        var result = new List<Entry>();
        if (Calculator.TryEvaluate(query, out var formatted))
        {
            result.Add(CalcEntry(query, formatted));
        }

        var order = new List<string> { SectionRecent, SectionSaved, SectionAppsAndFiles, SectionKeepAwake, SectionCommands };
        if (entries.Count > 0)
        {
            var lead = SectionOf(entries[0]);
            order.Remove(lead);
            order.Insert(0, lead);
        }

        foreach (var section in order)
        {
            var matched = entries.Where(entry => SectionOf(entry) == section).Take(Metrics.GroupCap).ToList();
            if (section == SectionCommands)
            {
                if (library.AskAgent.Length > 0)
                {
                    matched.Add(Ask(library.AskAgent, query));
                    if (library.Items.Any(static item => !item.IsFileClip && item.Kind != SavedRecord.KindFile))
                    {
                        matched.Add(AskLibrary(library.AskAgent, query));
                    }
                }

                matched.Add(Web(query));
            }

            Stamp(result, matched, section);
        }

        return result;
    }

    private static IReadOnlyList<Entry> Empty(Library library)
    {
        var result = new List<Entry>();
        if (library.Digest is { } digest)
        {
            Stamp(result, DigestEntries(digest), SectionMorning);
        }

        var recent = library.Clips
            .Where(clip => !clip.Pinned)
            .Select(clip => (When: clip.Changed, Entry: FromClip(library, clip)))
            .Concat(library.Items.Where(item => item.IsFileClip).Select(item => (When: item.CreatedAt, Entry: FromSaved(library, item))))
            .OrderByDescending(static pair => pair.When)
            .Take(Metrics.EmptyRecent)
            .Select(static pair => pair.Entry)
            .ToList();
        Stamp(result, recent, SectionRecent);
        var saved = library.Clips
            .Where(clip => clip.Pinned)
            .OrderByDescending(clip => clip.Changed)
            .Select(clip => FromClip(library, clip))
            .Concat(library.Snippets
                .Select(snippet => FromSnippet(library, snippet, ""))
                .Concat(library.Items.Where(item => !item.IsFileClip).Select(item => FromSaved(library, item)))
                .OrderBy(entry => entry.Title, StringComparer.CurrentCultureIgnoreCase))
            .Take(Metrics.EmptySaved)
            .ToList();
        Stamp(result, saved, SectionSaved);
        return result;
    }

    private static string SectionOf(Entry entry) => entry.Group switch
    {
        ResultGroup.Clips => entry.Pinned ? SectionSaved : SectionRecent,
        ResultGroup.Snippets => SectionSaved,
        ResultGroup.Files or ResultGroup.Applications => SectionAppsAndFiles,
        _ when entry.Kind == EntryKind.Command && CommandCatalog.IsKeepAwake(entry.Payload) => SectionKeepAwake,
        _ => SectionCommands,
    };

    private static void Stamp(List<Entry> result, List<Entry> entries, string section)
    {
        foreach (var entry in entries)
        {
            entry.Section = section;
            result.Add(entry);
        }
    }

    private static List<Entry> Pool(Library library)
    {
        var items = new List<Entry>();
        foreach (var clip in library.Clips)
        {
            items.Add(FromClip(library, clip));
        }

        foreach (var file in library.Files)
        {
            items.Add(FromFile(library, file));
        }

        foreach (var snippet in library.Snippets)
        {
            items.Add(FromSnippet(library, snippet, ""));
        }

        foreach (var item in library.Items)
        {
            items.Add(FromSaved(library, item));
        }

        foreach (var app in library.Apps)
        {
            items.Add(FromApp(library, app));
        }

        foreach (var command in CommandCatalog.Searchable)
        {
            items.Add(FromCommand(library, command));
        }

        return items;
    }

    private static Dictionary<string, Entry> IndexById(IEnumerable<Entry> entries)
    {
        var byId = new Dictionary<string, Entry>(StringComparer.Ordinal);
        foreach (var entry in entries)
        {
            byId.TryAdd(entry.Id, entry);
        }

        return byId;
    }

    private static Entry CalcEntry(string expression, string formatted) => new()
    {
        Id = "calc:" + expression,
        Kind = EntryKind.Calculation,
        Group = ResultGroup.Commands,
        Title = formatted,
        Detail = expression,
        Icon = RowIcon.Command,
        Payload = formatted,
    };

    private static Entry Ask(string agent, string query) => new()
    {
        Id = "ask:" + query,
        Kind = EntryKind.Ask,
        Group = ResultGroup.Commands,
        Title = "Ask " + agent + " “" + query + "”",
        Detail = "Sent to " + agent + " on this PC",
        Icon = RowIcon.Command,
        Payload = query,
    };

    /// <summary>The digest as rows, worded as on the Mac: each agent run that ended in the last day with its time, then the meetings with open to-dos with their day.</summary>
    private static List<Entry> DigestEntries(DigestCard digest)
    {
        var rows = digest.Runs.Select((run, index) => DigestRow("overnight:" + index.ToString(CultureInfo.InvariantCulture), run.Title, DigestTime(run.At))).ToList();
        foreach (var meeting in digest.Meetings)
        {
            var count = meeting.Todos.Count;
            var noun = count == 1 ? "open to-do" : "open to-dos";
            var name = meeting.Name.Length > 0 ? meeting.Name : "a meeting";
            rows.Add(DigestRow("todos:" + meeting.Name + ":" + meeting.When.ToString(CultureInfo.InvariantCulture), count.ToString(CultureInfo.InvariantCulture) + " " + noun + " for you from " + name, DigestDay(meeting.When)));
        }

        rows.AddRange(digest.Resurfaced.Select(static saved => new Entry
        {
            Id = "resurfaced:" + saved.Id,
            Kind = EntryKind.Saved,
            Group = ResultGroup.Snippets,
            Title = saved.Name,
            Detail = ResurfaceWords(saved.Reason),
            Icon = saved.Kind switch
            {
                SavedRecord.KindPage => RowIcon.Link,
                SavedRecord.KindFile => RowIcon.File,
                SavedRecord.KindVoice => RowIcon.Voice,
                _ => RowIcon.Text,
            },
            Payload = saved.Id,
        }));
        return rows;
    }

    internal static string ResurfaceWords(ResurfaceReason reason) => reason switch
    {
        ResurfaceReason.Related => "Related to what you copied",
        ResurfaceReason.Day => "Saved yesterday",
        _ => "Saved last week",
    };

    internal static string DigestTime(long milliseconds) =>
        DateTimeOffset.FromUnixTimeMilliseconds(milliseconds).LocalDateTime.ToString("t", CultureInfo.CurrentCulture);

    private static string DigestDay(long milliseconds) =>
        DateTimeOffset.FromUnixTimeMilliseconds(milliseconds).LocalDateTime.ToString("ddd", CultureInfo.CurrentCulture);

    private static Entry DigestRow(string id, string title, string detail) => new()
    {
        Id = "digest:" + id,
        Kind = EntryKind.Digest,
        Group = ResultGroup.Commands,
        Title = title,
        Detail = detail,
        Icon = RowIcon.Text,
    };

    private static Entry AskLibrary(string agent, string query) => new()
    {
        Id = "askLibrary:" + query,
        Kind = EntryKind.AskLibrary,
        Group = ResultGroup.Commands,
        Title = "Ask my library “" + query + "”",
        Detail = "The best matches in Saved go to " + agent + " on this PC",
        Icon = RowIcon.Command,
        Payload = query,
    };

    private static Entry Web(string query) => new()
    {
        Id = "web:" + query,
        Kind = EntryKind.Web,
        Group = ResultGroup.Web,
        Title = "Search the web for “" + query + "”",
        Icon = RowIcon.Globe,
        Payload = query,
    };

    // A Saved keyword, with or without the leading ";", puts that item first; the rest of the text fills its {query} blank.
    private static void ApplyKeyword(Library library, string query, List<Entry> entries)
    {
        var parts = query.TrimStart(';').Split(' ', 2, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0)
        {
            return;
        }

        var snippet = library.Snippets.FirstOrDefault(item => item.Keyword.Length > 0 && string.Equals(item.Keyword, parts[0], StringComparison.OrdinalIgnoreCase));
        var saved = snippet is null
            ? library.Items.FirstOrDefault(item => item.Keyword is { Length: > 0 } keyword && string.Equals(keyword, parts[0], StringComparison.OrdinalIgnoreCase))
            : null;
        var entry = snippet is not null
            ? FromSnippet(library, snippet, parts.Length > 1 ? parts[1] : "")
            : saved is not null ? FromSaved(library, saved) : null;
        if (entry is null)
        {
            return;
        }

        entries.RemoveAll(existing => existing.Id == entry.Id);
        entries.Insert(0, entry);
    }

    private static Entry FromClip(Library library, ClipSummary clip)
    {
        var usage = Use(library, "clip:" + clip.Id);
        var title = string.IsNullOrWhiteSpace(clip.Title) ? TextCapturePlan.FirstLine(clip.Body, Metrics.TitleLimit) : clip.Title;
        var colour = clip.Kind == "text" ? HexColour.Match(clip.Body.Trim()) : Match.Empty;
        return new Entry
        {
            Id = "clip:" + clip.Id,
            Kind = EntryKind.Clip,
            Group = ResultGroup.Clips,
            Title = title,
            Detail = ClipMeta(library, clip),
            Icon = ClipIcon(clip, colour.Success),
            Swatch = colour.Success ? SwatchDigits(colour.Value) : "",
            IconPath = clip.Kind == "files" ? clip.FilePath : "",
            Payload = clip.Id,
            Pinned = clip.Pinned,
            Keywords = [clip.Body, clip.SearchIndex ?? "", clip.SourceApp, clip.Kind],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? clip.Changed,
        };
    }

    private static RowIcon ClipIcon(ClipSummary clip, bool isColour)
    {
        if (isColour)
        {
            return RowIcon.Swatch;
        }

        return clip.Kind switch
        {
            "link" => RowIcon.Link,
            "image" => RowIcon.Image,
            "files" => RowIcon.File,
            _ => ShellLine.IsMatch(clip.Body.Trim()) && !clip.Body.Contains('\n') ? RowIcon.Code : RowIcon.Text,
        };
    }

    private static string SwatchDigits(string hex)
    {
        var digits = hex[1..];
        return digits.Length == ShortHexDigits
            ? string.Concat(digits.Select(digit => new string(digit, 2)))
            : digits[..6];
    }

    private static Entry FromFile(Library library, IndexedFile file)
    {
        var usage = Use(library, "file:" + file.Path);
        return new Entry
        {
            Id = "file:" + file.Path,
            Kind = EntryKind.File,
            Group = ResultGroup.Files,
            Title = file.Name,
            Detail = file.Folder,
            IconPath = file.IconPath,
            Directory = file.Directory,
            Payload = file.Path,
            Keywords = [file.Folder],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? file.Modified,
        };
    }

    private static Entry FromSnippet(Library library, SnippetRecord snippet, string argument)
    {
        var usage = Use(library, "snippet:" + snippet.Id);
        return new Entry
        {
            Id = "snippet:" + snippet.Id,
            Kind = EntryKind.Snippet,
            Group = ResultGroup.Snippets,
            Title = argument.Length > 0 ? SavedText.Fill(snippet.Name, argument, forAddress: false) : snippet.Name,
            Icon = SavedText.Opens(snippet) ? RowIcon.Globe : RowIcon.Text,
            Keyword = string.IsNullOrEmpty(snippet.Keyword) ? "" : ";" + snippet.Keyword,
            Argument = argument,
            Payload = snippet.Id,
            Keywords = [snippet.Keyword, snippet.Group, snippet.Body],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? 0,
        };
    }

    private static Entry FromSaved(Library library, SavedRecord item)
    {
        var usage = Use(library, "saved:" + item.Id);
        return new Entry
        {
            Id = "saved:" + item.Id,
            Kind = EntryKind.Saved,
            Group = item.IsFileClip ? ResultGroup.Clips : ResultGroup.Snippets,
            Title = item.DisplayName,
            Detail = SavedMeta(library, item),
            Icon = item.Kind switch
            {
                SavedRecord.KindPage => RowIcon.Link,
                SavedRecord.KindFile => RowIcon.File,
                SavedRecord.KindVoice => RowIcon.Voice,
                _ => RowIcon.Text,
            },
            Keyword = item.Keyword is { Length: > 0 } keyword ? ";" + keyword : "",
            Payload = item.Id,
            Keywords = [item.Keyword ?? "", item.Group ?? "", item.Address ?? "", item.FileName ?? "", TextLimits.Cut(item.NoteText, SearchableNoteCharacters), TextLimits.Cut(item.Transcript ?? "", SearchableNoteCharacters)],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? item.NewestChange,
        };
    }

    /// <summary>The words under a saved item's name, as on the Mac. A file clip, which sits with the recent clips, also says how long ago it came.</summary>
    private static string SavedMeta(Library library, SavedRecord item)
    {
        var words = SavedWords.Detail(item, library.PageMinutes.TryGetValue(item.Id, out var minutes) ? minutes : null);
        return !item.IsFileClip ? words : words.Length > 0 ? Ago(item.CreatedAt) + " · " + words : Ago(item.CreatedAt);
    }

    private static string AgentSessionsWords(int sessions) =>
        sessions == 0 ? "" : sessions.ToString(CultureInfo.InvariantCulture) + (sessions == 1 ? " session" : " sessions");

    private static Entry FromApp(Library library, IndexedApp app)
    {
        var usage = Use(library, "app:" + app.Path);
        return new Entry
        {
            Id = "app:" + app.Path,
            Kind = EntryKind.Application,
            Group = ResultGroup.Applications,
            Title = app.Name,
            IconPath = app.IconPath,
            Payload = app.Path,
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? 0,
        };
    }

    private static Entry FromCommand(Library library, YankCommand command)
    {
        var usage = Use(library, "command:" + command.Id);
        return new Entry
        {
            Id = "command:" + command.Id,
            Kind = EntryKind.Command,
            Group = ResultGroup.Commands,
            Title = command.Id == MeetingCommandId && library.MeetingRunning
                ? LiveMeetingTitle
                : command.Id == VoiceMemoCommandId && library.VoiceMemoRunning ? StopVoiceMemoTitle : command.PanelTitle ?? command.Title,
            Detail = command.Id == CommandCatalog.KeepAwakeForAgentsId ? AgentSessionsWords(library.AgentSessions) : command.Shortcut,
            Verb = CommandCatalog.IsKeepAwake(command.Id) && command.Id != CommandCatalog.AllowSleepId ? "Start" : "",
            Icon = RowIcon.Command,
            Payload = command.Id,
            Keywords = command.PanelTitle is null ? command.Keywords : command.Keywords.Prepend(command.Title).ToArray(),
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? 0,
        };
    }

    private static RankedItem Rank(Entry entry) => new()
    {
        Id = entry.Id,
        Group = entry.Group,
        Title = entry.Title,
        Detail = entry.Detail,
        Keywords = entry.Keywords,
        UsageWeight = entry.Usage,
        LastUsed = entry.LastUsed,
    };

    private static UsageRecord? Use(Library library, string key) => library.Usage.TryGetValue(key, out var usage) ? usage : null;

    private static string ClipMeta(Library library, ClipSummary clip)
    {
        var when = Ago(clip.Changed);
        var fromOtherDevice = clip.DeviceOrigin.Length > 0 && clip.DeviceOrigin != library.LocalDevice;
        if (!fromOtherDevice)
        {
            return when;
        }

        var name = clip.DeviceName.Length > 0 ? clip.DeviceName : library.DeviceNames.GetValueOrDefault(clip.DeviceOrigin, OtherDevice);
        return name + " · " + when;
    }

    internal static string Ago(long value)
    {
        var seconds = value > MillisecondsThreshold ? value / 1000 : value;
        var delta = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - seconds;
        if (delta < SecondsPerMinute)
        {
            return "now";
        }

        if (delta < SecondsPerHour)
        {
            return (delta / SecondsPerMinute).ToString(CultureInfo.InvariantCulture) + "m";
        }

        if (delta < SecondsPerDay)
        {
            return (delta / SecondsPerHour).ToString(CultureInfo.InvariantCulture) + "h";
        }

        if (delta < 2 * SecondsPerDay)
        {
            return "Yesterday";
        }

        return DateTimeOffset.FromUnixTimeSeconds(seconds).LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture);
    }

    private static string Fold(string text) => text.Trim().ToLowerInvariant();
}
