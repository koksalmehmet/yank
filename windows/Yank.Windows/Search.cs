// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Yank.Core;

namespace Yank.Windows;

internal sealed class Library
{
    public required IReadOnlyList<ClipSummary> Clips { get; init; }
    public required IReadOnlyList<SnippetRecord> Snippets { get; init; }
    public required IReadOnlyList<IndexedApp> Apps { get; init; }
    public required IReadOnlyList<IndexedFile> Files { get; init; }
    public required IReadOnlyDictionary<string, UsageRecord> Usage { get; init; }
    public required string AppSort { get; init; }
    public required IReadOnlyDictionary<string, string> Tops { get; init; }
    public required IReadOnlyDictionary<string, string> Aliases { get; init; }
}

internal static class LauncherSearch
{
    public static IReadOnlyList<Entry> Query(Library library, string text)
    {
        var (mode, remainder) = QueryPrefix.Parse(text);
        return mode switch
        {
            QueryMode.Snippets => Snippets(library, remainder),
            QueryMode.Emoji => Emoji(remainder),
            QueryMode.Calculator => Calculation(remainder),
            QueryMode.Commands => Commands(library, remainder, empty: false),
            _ => Mixed(library, text.Trim()),
        };
    }

    private static IReadOnlyList<Entry> Mixed(Library library, string query)
    {
        if (query.Length == 0)
        {
            return Empty(library);
        }

        var pool = Pool(library);
        var ranked = Ranking.Order(query, pool.Select(Rank).ToList());
        var byId = IndexById(pool);
        var entries = ranked.Select(item => byId[item.Id]).ToList();
        if (Calculator.TryEvaluate(query, out var formatted))
        {
            entries.Insert(0, CalcEntry(query, formatted));
        }

        ApplyAlias(library, query, entries);
        ApplyTop(library, query, entries);
        if (entries.Count == 0)
        {
            return [Web(query)];
        }

        var top = entries[0];
        top.Section = "";
        var result = new List<Entry> { top };
        AppendGroup(result, entries, ResultGroup.Clips, "Clips", top.Id);
        AppendGroup(result, entries, ResultGroup.Files, "Files", top.Id);
        AppendGroup(result, entries, ResultGroup.Snippets, "Snippets", top.Id);
        AppendGroup(result, entries, ResultGroup.Applications, "Applications", top.Id);
        AppendGroup(result, entries, ResultGroup.Commands, "Commands", top.Id);
        var web = Web(query);
        web.DividerBefore = true;
        result.Add(web);
        return result;
    }

    private static IReadOnlyList<Entry> Empty(Library library)
    {
        var result = new List<Entry>();
        var suggestions = library.Clips.Where(clip => !clip.Pinned).OrderByDescending(clip => clip.Changed).Take(Metrics.EmptySuggestions).Select(clip => FromClip(library, clip)).ToList();
        Stamp(result, suggestions, "Suggestions");
        var pinned = library.Clips.Where(clip => clip.Pinned).OrderByDescending(clip => clip.Changed).Select(clip => FromClip(library, clip)).ToList();
        Stamp(result, pinned, "Pinned");
        Stamp(result, Commands(library, "", empty: true).ToList(), "Commands");
        Stamp(result, SortApps(library).Take(Metrics.EmptyApps).ToList(), "Applications");

        return result;
    }

    private static void Stamp(List<Entry> result, List<Entry> entries, string section)
    {
        if (entries.Count == 0)
        {
            return;
        }

        foreach (var entry in entries)
        {
            entry.Section = section;
            result.Add(entry);
        }
    }

    private static void AppendGroup(List<Entry> result, List<Entry> entries, ResultGroup group, string section, string skipId)
    {
        var matched = entries.Where(entry => entry.Group == group && entry.Id != skipId).Take(Metrics.GroupCap).ToList();
        Stamp(result, matched, section);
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
            items.Add(FromSnippet(library, snippet));
        }

        foreach (var app in library.Apps)
        {
            items.Add(FromApp(library, app));
        }

        foreach (var command in CommandCatalog.For(CommandPlaces.Launcher))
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

    private static IReadOnlyList<Entry> Snippets(Library library, string remainder)
    {
        var entries = library.Snippets.Select(snippet => FromSnippet(library, snippet)).ToList();
        if (remainder.Length == 0)
        {
            foreach (var entry in entries)
            {
                entry.Section = "Snippets";
            }

            return entries;
        }

        return Ranked(remainder, entries, "Snippets");
    }

    private static IReadOnlyList<Entry> Commands(Library library, string remainder, bool empty)
    {
        var entries = CommandCatalog.For(CommandPlaces.Launcher).Select(command => FromCommand(library, command)).ToList();
        if (empty || remainder.Length == 0)
        {
            if (!empty)
            {
                foreach (var entry in entries)
                {
                    entry.Section = "Commands";
                }
            }

            return empty ? entries.Take(Metrics.EmptyApps).ToList() : entries;
        }

        return Ranked(remainder, entries, "Commands");
    }

    private static IReadOnlyList<Entry> Emoji(string remainder)
    {
        return EmojiCatalog.Match(remainder, Metrics.EmojiCap).Select(entry => new Entry
        {
            Id = "emoji:" + entry.Glyph,
            Kind = EntryKind.Emoji,
            Group = ResultGroup.Snippets,
            Title = entry.Glyph + "  " + entry.Name,
            Payload = entry.Glyph,
            Section = "Emoji",
        }).ToList();
    }

    private static IReadOnlyList<Entry> Calculation(string remainder)
    {
        return Calculator.TryEvaluate(remainder, out var formatted) ? [CalcEntry(remainder, formatted)] : [];
    }

    private static Entry CalcEntry(string expression, string formatted) => new()
    {
        Id = "calc:" + expression,
        Kind = EntryKind.Calculation,
        Group = ResultGroup.Commands,
        Title = formatted,
        Detail = expression,
        Payload = formatted,
    };

    private static Entry Web(string query) => new()
    {
        Id = "web:" + query,
        Kind = EntryKind.Web,
        Group = ResultGroup.Web,
        Title = "Search the web for \"" + query + "\"",
        Payload = query,
    };

    private static List<Entry> Ranked(string query, List<Entry> entries, string section)
    {
        var order = Ranking.Order(query, entries.Select(Rank).ToList());
        var byId = IndexById(entries);
        var result = new List<Entry>();
        foreach (var item in order.Take(Metrics.GroupCap))
        {
            var entry = byId[item.Id];
            entry.Section = section;
            result.Add(entry);
        }

        return result;
    }

    private static List<Entry> SortApps(Library library)
    {
        var entries = library.Apps.Select(app => FromApp(library, app)).ToList();
        entries.Sort((left, right) => library.AppSort switch
        {
            "name" => string.Compare(left.Title, right.Title, StringComparison.CurrentCultureIgnoreCase),
            "recent" => right.LastUsed.CompareTo(left.LastUsed),
            _ => right.Usage.CompareTo(left.Usage) is var usage && usage != 0
                ? usage
                : string.Compare(left.Title, right.Title, StringComparison.CurrentCultureIgnoreCase),
        });
        return entries;
    }

    private static void ApplyTop(Library library, string query, List<Entry> entries)
    {
        if (!library.Tops.TryGetValue(Fold(query), out var id))
        {
            return;
        }

        var index = entries.FindIndex(entry => entry.Id == id);
        if (index > 0)
        {
            var entry = entries[index];
            entries.RemoveAt(index);
            entries.Insert(0, entry);
        }
    }

    private static void ApplyAlias(Library library, string query, List<Entry> entries)
    {
        if (!library.Aliases.TryGetValue(Fold(query), out var id) || entries.Any(entry => entry.Id == id))
        {
            return;
        }

        var entry = Find(library, id);
        if (entry is not null)
        {
            entries.Insert(0, entry);
        }
    }

    internal static Entry? Find(Library library, string id)
    {
        if (id.StartsWith("clip:", StringComparison.Ordinal))
        {
            var clip = library.Clips.FirstOrDefault(item => item.Id == id["clip:".Length..]);
            return clip is null ? null : FromClip(library, clip);
        }

        if (id.StartsWith("file:", StringComparison.Ordinal))
        {
            var file = library.Files.FirstOrDefault(item => item.Path == id["file:".Length..]);
            return file is null ? null : FromFile(library, file);
        }

        if (id.StartsWith("app:", StringComparison.Ordinal))
        {
            var app = library.Apps.FirstOrDefault(item => item.Path == id["app:".Length..]);
            return app is null ? null : FromApp(library, app);
        }

        if (id.StartsWith("snippet:", StringComparison.Ordinal))
        {
            var snippet = library.Snippets.FirstOrDefault(item => item.Id == id["snippet:".Length..]);
            return snippet is null ? null : FromSnippet(library, snippet);
        }

        if (id.StartsWith("command:", StringComparison.Ordinal))
        {
            var command = CommandCatalog.Find(id["command:".Length..]);
            return command is null ? null : FromCommand(library, command);
        }

        return null;
    }

    private static Entry FromClip(Library library, ClipSummary clip) => ClipEntry(clip, library.Usage);

    internal static Entry ClipEntry(ClipSummary clip, IReadOnlyDictionary<string, UsageRecord> usageByKey)
    {
        var usage = usageByKey.TryGetValue("clip:" + clip.Id, out var found) ? found : null;
        var title = string.IsNullOrWhiteSpace(clip.Title) ? TextCapturePlan.FirstLine(clip.Body, Metrics.TitleLimit) : clip.Title;
        return new Entry
        {
            Id = "clip:" + clip.Id,
            Kind = EntryKind.Clip,
            Group = ResultGroup.Clips,
            Title = title,
            Detail = ClipDetail(clip),
            IconPath = clip.Kind == "files" ? clip.FilePath : clip.SourceApp,
            Directory = false,
            Payload = clip.Id,
            Pinned = clip.Pinned,
            Keywords = [clip.Body, clip.SearchIndex ?? "", clip.SourceApp, clip.Kind],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? clip.Changed,
        };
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

    private static Entry FromSnippet(Library library, SnippetRecord snippet)
    {
        var usage = Use(library, "snippet:" + snippet.Id);
        return new Entry
        {
            Id = "snippet:" + snippet.Id,
            Kind = EntryKind.Snippet,
            Group = ResultGroup.Snippets,
            Title = snippet.Name,
            Detail = string.IsNullOrEmpty(snippet.Keyword) ? "" : ";" + snippet.Keyword,
            Payload = snippet.Id,
            Keywords = [snippet.Keyword, snippet.Body],
            Usage = usage?.Weight ?? 0,
            LastUsed = usage?.LastUsed ?? 0,
        };
    }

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
            Title = command.Title,
            Detail = command.Shortcut,
            Payload = command.Id,
            Keywords = command.Keywords,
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

    private static string ClipDetail(ClipSummary clip)
    {
        var source = string.IsNullOrEmpty(clip.SourceApp) ? "" : Path.GetFileNameWithoutExtension(clip.SourceApp);
        var when = Ago(clip.Changed);
        if (source.Length == 0)
        {
            return when;
        }

        return source + " · " + when;
    }

    private static string Ago(long value)
    {
        var seconds = value > 10_000_000_000 ? value / 1000 : value;
        var delta = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - seconds;
        if (delta < 60)
        {
            return "just now";
        }

        if (delta < 3600)
        {
            return (delta / 60).ToString(System.Globalization.CultureInfo.InvariantCulture) + " min";
        }

        if (delta < 86400)
        {
            return (delta / 3600).ToString(System.Globalization.CultureInfo.InvariantCulture) + " hr";
        }

        if (delta < 172800)
        {
            return "yesterday";
        }

        return DateTimeOffset.FromUnixTimeSeconds(seconds).LocalDateTime.ToString("d");
    }

    private static string Fold(string text) => text.Trim().ToLowerInvariant();
}
