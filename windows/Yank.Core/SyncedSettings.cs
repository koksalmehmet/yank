// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;
using System.Text.Json.Nodes;

namespace Yank.Core;

public sealed record VocabularyTerm(string Term, IReadOnlyList<string> SoundsLike);

public sealed record WordReplacement(string From, string To);

public sealed record AppStyle(string Platform, string App, string Name, string Style)
{
    /// <summary>Whether the style is for this platform. Another device may have written the name in other letters.</summary>
    public bool IsWindows => string.Equals(Platform, SyncedSettings.WindowsPlatform, StringComparison.OrdinalIgnoreCase);
}

public sealed record DigestSetting(bool Enabled, int Minutes);

/// <summary>
/// The settings that travel on the synced settings record next to "Keep clips for". Each key is a field with
/// its own change time, merged on its own: the larger time wins, and an equal time takes the larger UTF-8 of the
/// value written as sorted compact JSON.
/// </summary>
public sealed class SyncedSettings
{
    public const string VocabularyKey = "vocabulary";
    public const string ReplacementsKey = "replacements";
    public const string AppStylesKey = "appStyles";
    public const string AutoClearSecondsKey = "autoClearSeconds";
    public const string CleanLinksKey = "cleanLinks";
    public const string SpeechModelKey = "speechModel";
    public const string SpeechLanguageKey = "speechLanguage";
    public const string DigestKey = "digest";

    public const int MaxAutoClearSeconds = 3600;
    public const int DefaultDigestMinutes = 480;
    public const string WindowsPlatform = "windows";
    public const string AutoLanguage = "auto";

    private const string StoreKey = "synced.fields";
    private const string ValueKey = "value";
    private const string ChangedAtKey = "changedAt";
    private const int MaxVocabulary = 500;
    private const int MaxReplacements = 500;
    private const int MaxAppStyles = 200;
    private const int MaxSoundsLike = 8;
    private const int MinSoundsLikeLength = 2;
    private const int MaxTermLength = 64;
    private const int MaxFromLength = 128;
    private const int MaxToLength = 256;
    private const int MaxAppLength = 256;
    private const int MaxStyleNameLength = 64;
    private const int MaxSpeechModelLength = 64;
    public const int MaxDigestMinutes = 1439;
    private static readonly string[] Styles = ["formal", "casual", "concise", "verbatim"];
    private static readonly string[] Keys =
    [
        VocabularyKey, ReplacementsKey, AppStylesKey, AutoClearSecondsKey, CleanLinksKey, SpeechModelKey, SpeechLanguageKey, DigestKey,
    ];

    private static readonly object Gate = new();
    private readonly YankDatabase _database;

    public SyncedSettings(YankDatabase database)
    {
        _database = database;
    }

    public int AutoClearSeconds => ReadInt(AutoClearSecondsKey) is { } value ? (int)value : 0;

    public bool CleanLinks => ReadBool(CleanLinksKey) ?? true;

    public string? SpeechModel => ReadString(SpeechModelKey);

    public string SpeechLanguage => ReadString(SpeechLanguageKey) ?? AutoLanguage;

    public DigestSetting Digest
    {
        get
        {
            if (ReadValue(DigestKey) is JsonObject value)
            {
                return new DigestSetting(value["enabled"]!.GetValue<bool>(), value["minutes"]!.GetValue<int>());
            }

            return new DigestSetting(true, DefaultDigestMinutes);
        }
    }

    public IReadOnlyList<VocabularyTerm> Vocabulary
    {
        get
        {
            if (ReadValue(VocabularyKey) is not JsonArray items)
            {
                return [];
            }

            return items.Select(static item =>
            {
                var entry = item!.AsObject();
                var sounds = entry["soundsLike"] is JsonArray array ? array.Select(static text => text!.GetValue<string>()).ToArray() : [];
                return new VocabularyTerm(entry["term"]!.GetValue<string>(), sounds);
            }).ToArray();
        }
    }

    public IReadOnlyList<WordReplacement> Replacements
    {
        get
        {
            if (ReadValue(ReplacementsKey) is not JsonArray items)
            {
                return [];
            }

            return items.Select(static item => new WordReplacement(item!["from"]!.GetValue<string>(), item["to"]!.GetValue<string>())).ToArray();
        }
    }

    /// <summary>The entries of every platform: a device writes the whole list back and uses only its own.</summary>
    public IReadOnlyList<AppStyle> AppStyles
    {
        get
        {
            if (ReadValue(AppStylesKey) is not JsonArray items)
            {
                return [];
            }

            return items.Select(static item => new AppStyle(
                item!["platform"]!.GetValue<string>(),
                item["app"]!.GetValue<string>(),
                item["name"]!.GetValue<string>(),
                item["style"]!.GetValue<string>())).ToArray();
        }
    }

    public void SetAutoClearSeconds(int seconds, long changedAt) => Set(AutoClearSecondsKey, JsonValue.Create(seconds)!, changedAt);

    public void SetCleanLinks(bool enabled, long changedAt) => Set(CleanLinksKey, JsonValue.Create(enabled)!, changedAt);

    public void SetSpeechModel(string model, long changedAt) => Set(SpeechModelKey, JsonValue.Create(model)!, changedAt);

    public void SetSpeechLanguage(string language, long changedAt) => Set(SpeechLanguageKey, JsonValue.Create(language)!, changedAt);

    public void SetDigest(DigestSetting digest, long changedAt) =>
        Set(DigestKey, new JsonObject { ["enabled"] = digest.Enabled, ["minutes"] = digest.Minutes }, changedAt);

    public void SetVocabulary(IReadOnlyList<VocabularyTerm> terms, long changedAt)
    {
        var array = new JsonArray();
        foreach (var term in terms)
        {
            var entry = new JsonObject { ["term"] = term.Term };
            if (term.SoundsLike.Count > 0)
            {
                entry["soundsLike"] = new JsonArray(term.SoundsLike.Select(static text => (JsonNode?)JsonValue.Create(text)).ToArray());
            }

            array.Add(entry);
        }

        Set(VocabularyKey, array, changedAt);
    }

    public void SetReplacements(IReadOnlyList<WordReplacement> replacements, long changedAt) =>
        Set(ReplacementsKey, new JsonArray(replacements.Select(static item => (JsonNode?)new JsonObject { ["from"] = item.From, ["to"] = item.To }).ToArray()), changedAt);

    public void SetAppStyles(IReadOnlyList<AppStyle> styles, long changedAt) =>
        Set(AppStylesKey, new JsonArray(styles.Select(static item => (JsonNode?)new JsonObject
        {
            ["platform"] = item.Platform,
            ["app"] = item.App,
            ["name"] = item.Name,
            ["style"] = item.Style,
        }).ToArray()), changedAt);

    /// <summary>The local fields as they are published: each key maps to an object with value and changedAt.</summary>
    public JsonObject Snapshot()
    {
        lock (Gate)
        {
            return Load();
        }
    }

    /// <summary>
    /// Writes the local fields into a settings record that already holds what the server has. A local field
    /// replaces the one on the record when it wins the merge, or when the record has none; a field the record holds
    /// that this device cannot read, or has no value for, stays as it is.
    /// </summary>
    public void ApplyTo(JsonObject item)
    {
        var local = Snapshot();
        foreach (var key in Keys)
        {
            if (local[key] is not JsonObject localField)
            {
                continue;
            }

            // A field on the record that this device cannot read stays as it came: it may be newer, and it is not this device's to replace.
            if (item[key] is { } remoteNode && (remoteNode is not JsonObject remoteField || !IsValidField(key, remoteField) || !Wins(localField, remoteField)))
            {
                continue;
            }

            item[key] = localField.DeepClone();
        }
    }

    /// <summary>Takes the fields of a record from another device that win against the local ones. Returns true when any changed.</summary>
    public bool MergeRemote(JsonObject remote)
    {
        lock (Gate)
        {
            var local = Load();
            var changed = false;
            foreach (var key in Keys)
            {
                if (remote[key] is not JsonObject field || !IsValidField(key, field))
                {
                    continue;
                }

                if (local[key] is JsonObject current && !Wins(field, current))
                {
                    continue;
                }

                local[key] = field.DeepClone();
                changed = true;
            }

            if (changed)
            {
                _database.SetSetting(StoreKey, CanonicalJson.Serialize(local));
            }

            return changed;
        }
    }

    /// <summary>One term per line, with the spellings the engine tends to write for it after a colon: <c>Yank: yank, yanc</c>.</summary>
    public static string FormatVocabulary(IReadOnlyList<VocabularyTerm> terms) =>
        string.Join('\n', terms.Select(static term => term.SoundsLike.Count == 0 ? term.Term : term.Term + ": " + string.Join(", ", term.SoundsLike)));

    public static bool TryParseVocabulary(string text, out IReadOnlyList<VocabularyTerm> terms, out string error)
    {
        var parsed = new List<VocabularyTerm>();
        terms = parsed;
        error = "";
        foreach (var line in Lines(text))
        {
            var colon = line.IndexOf(':', StringComparison.Ordinal);
            var term = (colon < 0 ? line : line[..colon]).Trim();
            var sounds = colon < 0
                ? new List<string>()
                : line[(colon + 1)..].Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
            if (Length(term) is < 1 or > MaxTermLength || sounds.Count > MaxSoundsLike || sounds.Any(static spelling => Length(spelling) is < MinSoundsLikeLength or > MaxTermLength))
            {
                error = "“" + line + "” is not a term Yank can use. A term has up to " + MaxTermLength + " characters, and up to " + MaxSoundsLike + " spellings of at least " + MinSoundsLikeLength + ".";
                return false;
            }

            parsed.Add(new VocabularyTerm(term, sounds));
        }

        if (parsed.Count > MaxVocabulary)
        {
            error = "Yank keeps up to " + MaxVocabulary + " terms.";
            return false;
        }

        return true;
    }

    /// <summary>One replacement per line: <c>what is heard -> what to write</c>.</summary>
    public static string FormatReplacements(IReadOnlyList<WordReplacement> replacements) =>
        string.Join('\n', replacements.Select(static item => item.From + " -> " + item.To));

    public static bool TryParseReplacements(string text, out IReadOnlyList<WordReplacement> replacements, out string error)
    {
        var parsed = new List<WordReplacement>();
        replacements = parsed;
        error = "";
        foreach (var line in Lines(text))
        {
            var arrow = line.IndexOf("->", StringComparison.Ordinal);
            var from = arrow < 0 ? "" : line[..arrow].Trim();
            var to = arrow < 0 ? "" : line[(arrow + 2)..].Trim();
            if (Length(from) is < 1 or > MaxFromLength || Length(to) > MaxToLength)
            {
                error = "“" + line + "” needs the form: what is heard -> what to write.";
                return false;
            }

            parsed.Add(new WordReplacement(from, to));
        }

        if (parsed.Count > MaxReplacements)
        {
            error = "Yank keeps up to " + MaxReplacements + " replacements.";
            return false;
        }

        return true;
    }

    /// <summary>One program per line: <c>chrome.exe: casual</c>. Only the entries of this platform are shown; the others are kept.</summary>
    public static string FormatAppStyles(IReadOnlyList<AppStyle> styles) =>
        string.Join('\n', styles.Where(static style => style.IsWindows).Select(static style => style.App + ": " + style.Style));

    public static bool TryParseAppStyles(string text, IReadOnlyList<AppStyle> current, out IReadOnlyList<AppStyle> styles, out string error)
    {
        var parsed = current.Where(static style => !style.IsWindows).ToList();
        styles = parsed;
        error = "";
        foreach (var line in Lines(text))
        {
            var colon = line.LastIndexOf(':');
            var app = colon < 0 ? "" : line[..colon].Trim();
            var style = colon < 0 ? "" : line[(colon + 1)..].Trim().ToLowerInvariant();
            if (Length(app) is < 1 or > MaxAppLength || !Styles.Contains(style))
            {
                error = "“" + line + "” needs the form: program.exe: " + string.Join(", ", Styles) + ".";
                return false;
            }

            parsed.Add(new AppStyle(WindowsPlatform, app, app, style));
        }

        if (parsed.Count > MaxAppStyles)
        {
            error = "Yank keeps up to " + MaxAppStyles + " styles.";
            return false;
        }

        return true;
    }

    private static IEnumerable<string> Lines(string text) =>
        text.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

    private void Set(string key, JsonNode value, long changedAt)
    {
        if (!IsValid(key, value))
        {
            throw new ArgumentException("The value is outside what the synced setting " + key + " allows.");
        }

        lock (Gate)
        {
            var local = Load();
            local[key] = new JsonObject { [ValueKey] = value, [ChangedAtKey] = changedAt };
            _database.SetSetting(StoreKey, CanonicalJson.Serialize(local));
        }
    }

    private JsonObject Load()
    {
        var json = _database.GetSetting(StoreKey);
        return json is not null && JsonNode.Parse(json) is JsonObject stored ? stored : new JsonObject();
    }

    private JsonNode? ReadValue(string key)
    {
        JsonObject local;
        lock (Gate)
        {
            local = Load();
        }

        return local[key] is JsonObject field && IsValidField(key, field) ? field[ValueKey] : null;
    }

    private long? ReadInt(string key) =>
        ReadValue(key) is JsonValue value && value.TryGetValue<long>(out var number) ? number : null;

    private bool? ReadBool(string key) =>
        ReadValue(key) is JsonValue value && value.TryGetValue<bool>(out var flag) ? flag : null;

    private string? ReadString(string key) =>
        ReadValue(key) is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private static bool Wins(JsonObject candidate, JsonObject incumbent)
    {
        var candidateAt = candidate[ChangedAtKey]!.GetValue<long>();
        var incumbentAt = incumbent[ChangedAtKey]!.GetValue<long>();
        if (candidateAt != incumbentAt)
        {
            return candidateAt > incumbentAt;
        }

        var candidateBytes = CanonicalJson.SerializeToUtf8Bytes(candidate[ValueKey]);
        var incumbentBytes = CanonicalJson.SerializeToUtf8Bytes(incumbent[ValueKey]);
        return candidateBytes.AsSpan().SequenceCompareTo(incumbentBytes.AsSpan()) > 0;
    }

    private static bool IsValidField(string key, JsonObject field) =>
        field[ChangedAtKey] is JsonValue changedAt && changedAt.TryGetValue<long>(out _) && field.ContainsKey(ValueKey) && IsValid(key, field[ValueKey]);

    /// <summary>The size a cap counts: Unicode scalar values (code points), the same on every platform.</summary>
    private static int Length(string text) => text.EnumerateRunes().Count();

    private static bool IsText(JsonNode? node, int minimum, int maximum, out string text)
    {
        text = "";
        if (node is not JsonValue value || !value.TryGetValue<string>(out var found))
        {
            return false;
        }

        var length = Length(found);
        text = found;
        return length >= minimum && length <= maximum;
    }

    private static bool IsValid(string key, JsonNode? value)
    {
        switch (key)
        {
            case VocabularyKey:
                return value is JsonArray terms && terms.Count <= MaxVocabulary && terms.All(IsVocabularyEntry);
            case ReplacementsKey:
                return value is JsonArray replacements && replacements.Count <= MaxReplacements && replacements.All(static item =>
                    item is JsonObject entry && IsText(entry["from"], 1, MaxFromLength, out _) && IsText(entry["to"], 0, MaxToLength, out _));
            case AppStylesKey:
                return value is JsonArray styles && styles.Count <= MaxAppStyles && styles.All(static item =>
                    item is JsonObject entry
                    && IsText(entry["platform"], 1, MaxAppLength, out _)
                    && IsText(entry["app"], 1, MaxAppLength, out _)
                    && IsText(entry["name"], 0, MaxStyleNameLength, out _)
                    && IsText(entry["style"], 1, MaxAppLength, out var style)
                    && Styles.Contains(style));
            case AutoClearSecondsKey:
                return value is JsonValue seconds && seconds.TryGetValue<long>(out var count) && count >= 0 && count <= MaxAutoClearSeconds;
            case CleanLinksKey:
                return value is JsonValue flag && flag.TryGetValue<bool>(out _);
            case SpeechModelKey:
                return IsText(value, 1, MaxSpeechModelLength, out var model) && model.All(IsModelCharacter);
            case SpeechLanguageKey:
                return IsText(value, 1, MaxAppLength, out _);
            case DigestKey:
                return value is JsonObject digest
                    && digest["enabled"] is JsonValue enabled && enabled.TryGetValue<bool>(out _)
                    && digest["minutes"] is JsonValue minutes && minutes.TryGetValue<long>(out var time) && time >= 0 && time <= MaxDigestMinutes;
            default:
                return false;
        }
    }

    private static bool IsVocabularyEntry(JsonNode? item)
    {
        if (item is not JsonObject entry || !IsText(entry["term"], 1, MaxTermLength, out _))
        {
            return false;
        }

        if (entry["soundsLike"] is null)
        {
            return true;
        }

        return entry["soundsLike"] is JsonArray sounds && sounds.Count <= MaxSoundsLike && sounds.All(static text => IsText(text, MinSoundsLikeLength, MaxTermLength, out _));
    }

    private static bool IsModelCharacter(char character) =>
        character is >= 'a' and <= 'z' or >= '0' and <= '9' or '.' or '_' or '-';
}
