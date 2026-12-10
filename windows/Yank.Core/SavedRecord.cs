// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;
using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>A speaker a meeting transcript labels, such as S1.</summary>
public sealed record SavedSpeaker(string Id, string Name);

/// <summary>One action item of a meeting. Due is milliseconds since 1970.</summary>
public sealed record SavedTodo(string Id, string Text, bool Done, string? Owner, long? Due)
{
    /// <summary>A to-do id is 8 to 32 characters. This one is 12 random hex digits, the same rule every client uses.</summary>
    private const int IdBytes = 6;

    public static string NewId() => Convert.ToHexString(RandomNumberGenerator.GetBytes(IdBytes)).ToLowerInvariant();
}

/// <summary>
/// One Saved item that is a note, a page, a meeting, a file or a voice memo; text and link items stay snippets and quicklinks. The shape is
/// docs/SYNC-ITEMS.md, "Saved items". The item is kept as the JSON object the record carries, so a field or a kind this build
/// does not know survives a merge unchanged. Every field is an object with a value and a changedAt; kind, createdAt and the
/// origin keys have no clock.
/// </summary>
public sealed class SavedRecord
{
    public const string Collection = "saved";
    public const string ItemKey = "saved";

    public const string KindNote = "note";
    public const string KindPage = "page";
    public const string KindMeeting = "meeting";
    public const string KindFile = "file";
    public const string KindVoice = "voice";

    public const string FileText = "text";
    public const string FileTranscript = "transcript";
    public const string FileContent = "content";

    public const string OriginShelf = "shelf";
    public const string OriginCopy = "copy";
    public const string OriginShare = "share";
    public const string OriginSave = "save";

    public const int MaxNoteBytes = 64 * 1024;
    public const int MaxPageTextBytes = 2 * 1024 * 1024;
    public const int MaxTranscriptBytes = 8 * 1024 * 1024;
    public const int MaxSummaryBytes = 64 * 1024;
    public const int MaxAddressCharacters = 2048;
    public const int MaxTitleCharacters = 256;
    public const int MaxNameCharacters = 80;
    public const int MaxFileNameCharacters = 255;

    private const string KindKey = "kind";
    private const string CreatedKey = "createdAt";
    private const string NameKey = "name";
    private const string KeywordKey = "keyword";
    private const string GroupKey = "group";
    private const string DeletedKey = "deleted";
    private const string TextKey = "text";
    private const string RenamedKey = "renamed";
    private const string AddressKey = "address";
    private const string TitleKey = "title";
    private const string ReadIndexKey = "readIndex";
    private const string HasTextKey = "hasText";
    private const string StartedKey = "startedAt";
    private const string EndedKey = "endedAt";
    private const string SpeakersKey = "speakers";
    private const string SummaryKey = "summary";
    private const string DecisionsKey = "decisions";
    private const string TodosKey = "todos";
    private const string HasTranscriptKey = "hasTranscript";
    private const string HasAudioKey = "hasAudio";
    private const string KeptKey = "kept";
    private const string OpenedKey = "openedAt";
    private const string DismissedKey = "dismissedAt";
    private const string DurationKey = "durationMs";
    private const string MimeKey = "mime";
    private const string TranscriptKey = "transcript";
    private const string ValueKey = "value";
    private const string ChangedKey = "changedAt";
    private const string OctetStream = "application/octet-stream";
    private const string DefaultNoteName = "Note";
    private const string DefaultVoiceName = "Voice memo";
    private const int MaxDeviceNameBytes = 64;
    private const int MaxSpeakers = 16;
    private const int MaxDecisions = 200;
    private const int MaxDecisionCharacters = 1024;
    private const int MaxTodos = 200;
    private const int MaxTodoCharacters = 1024;

    private static readonly HashSet<string> Kinds = [KindNote, KindPage, KindMeeting, KindFile, KindVoice];

    private SavedRecord(string id, JsonObject item)
    {
        Id = id;
        Item = item;
    }

    /// <summary>The record id as 32 lowercase hex digits.</summary>
    public string Id { get; }

    /// <summary>The object the envelope carries under "saved". Do not change it; use the With methods.</summary>
    public JsonObject Item { get; }

    public string Kind => Attribute(KindKey) ?? "";

    public long CreatedAt => Timestamps.ToMilliseconds(LongAttribute(CreatedKey) ?? 0);

    /// <summary>True for a kind this build shows. Any other kind is kept and shown nowhere.</summary>
    public bool IsKnownKind => Kinds.Contains(Kind);

    public string Name => Text(NameKey) ?? "";

    public string? Keyword => Text(KeywordKey);

    public string? Group => Text(GroupKey) is { } group && group.Trim().Length > 0 ? group : null;

    public bool IsDeleted => Bool(DeletedKey) ?? false;

    public string? DeviceOrigin => Attribute("deviceOrigin");

    public string? DeviceName => Attribute("deviceName");

    // Note
    public string NoteText => Text(TextKey) ?? "";

    public bool IsRenamed => Bool(RenamedKey) ?? false;

    // Page
    public string? Address => Text(AddressKey);

    public string PageTitle => Text(TitleKey) ?? "";

    public int ReadIndex => (int)Math.Clamp(Long(ReadIndexKey) ?? 0, 0, int.MaxValue);

    public bool HasText => Bool(HasTextKey) ?? false;

    // Meeting
    public long? StartedAt => Timestamps.ToMilliseconds(Long(StartedKey));

    public long? EndedAt => Timestamps.ToMilliseconds(Long(EndedKey));

    public string Summary => Text(SummaryKey) ?? "";

    public bool HasTranscript => Bool(HasTranscriptKey) ?? false;

    public bool HasAudio => Bool(HasAudioKey) ?? false;

    public IReadOnlyList<SavedSpeaker> Speakers => ListOf(SpeakersKey)
        .OfType<JsonObject>()
        .Select(static speaker => Str(speaker, "id") is { } id ? new SavedSpeaker(id, Str(speaker, "name") ?? "") : null)
        .OfType<SavedSpeaker>()
        .ToArray();

    public IReadOnlyList<string> Decisions => ListOf(DecisionsKey)
        .Select(static node => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null)
        .OfType<string>()
        .ToArray();

    public IReadOnlyList<SavedTodo> Todos => ListOf(TodosKey)
        .OfType<JsonObject>()
        .Select(static todo => Str(todo, "id") is { } id
            ? new SavedTodo(id, Str(todo, "text") ?? "", todo["done"] is JsonValue done && done.TryGetValue<bool>(out var finished) && finished, Str(todo, "owner"), Timestamps.ToMilliseconds(NumberOf(todo["due"])))
            : null)
        .OfType<SavedTodo>()
        .ToArray();

    public long? OpenedAt => Timestamps.ToMilliseconds(Long(OpenedKey));

    public long? DismissedAt => Timestamps.ToMilliseconds(Long(DismissedKey));

    public long DurationMs => Math.Max(LongAttribute(DurationKey) ?? 0, 0);

    public string? Mime => Attribute(MimeKey);

    public string? Transcript => Text(TranscriptKey);

    // File
    public string? FileName => Attribute("fileName");

    public string? MimeType => Attribute("type");

    public long? Size => LongAttribute("size");

    public string? Sha256 => Attribute("sha256");

    public string? Origin => Attribute("origin");

    /// <summary>A Saved file stays. A file clip is deleted by "Keep clips for".</summary>
    public bool IsKept => Bool(KeptKey) ?? false;

    /// <summary>A file that is a clip, not a Saved item: it shows with the recent clips until it is kept.</summary>
    public bool IsFileClip => Kind == KindFile && !IsKept;

    /// <summary>The files this record carries now, by the name the envelope gives them. A deleted record names none.</summary>
    public IReadOnlySet<string> FileNames
    {
        get
        {
            if (IsDeleted)
            {
                return new HashSet<string>();
            }

            return Kind switch
            {
                KindPage when HasText => new HashSet<string> { FileText },
                KindMeeting => MeetingFileNames(),
                KindFile or KindVoice => new HashSet<string> { FileContent },
                _ => new HashSet<string>(),
            };
        }
    }

    private HashSet<string> MeetingFileNames()
    {
        var names = new HashSet<string>();
        if (HasTranscript)
        {
            names.Add(FileTranscript);
        }

        if (HasAudio)
        {
            names.Add(FileContent);
        }

        return names;
    }

    /// <summary>When the record last changed anywhere.</summary>
    public long NewestChange => Item.Select(static pair => ClockOf(pair.Value)).Where(static clock => clock is not null).Select(static clock => clock!.Value).Append(CreatedAt).Max();

    /// <summary>The name to show in a list.</summary>
    public string DisplayName
    {
        get
        {
            if (Name.Length > 0)
            {
                return Name;
            }

            return Kind switch
            {
                KindPage => PageTitle.Length > 0 ? PageTitle : Address ?? "",
                KindFile => FileName ?? "",
                KindVoice => DefaultVoiceName,
                _ => "",
            };
        }
    }

    // Reading an envelope

    /// <summary>Rebuilds a record from the saved object of an envelope. Null when it has no kind or creation time.</summary>
    public static SavedRecord? FromItem(string id, JsonObject item)
    {
        var kind = item[KindKey] is JsonValue kindValue && kindValue.TryGetValue<string>(out var text) ? text : null;
        return string.IsNullOrEmpty(kind) || NumberOf(item[CreatedKey]) is null ? null : new SavedRecord(id, (JsonObject)item.DeepClone());
    }

    /// <summary>The item an envelope carries: the saved object inside an object with one key.</summary>
    public JsonObject ToEnvelopeItem() => new() { [ItemKey] = Item.DeepClone() };

    // Changes. Each returns a new record; the old one stays as it was.

    /// <summary>Sets one field. The change time is nowMs, or one millisecond after the field's last change when that is later.</summary>
    public SavedRecord With(string key, JsonNode? value, long nowMs)
    {
        if (IsDeleted)
        {
            return this;
        }

        var current = FieldObject(key);
        if (current is not null && SameValue(current[ValueKey], value))
        {
            return this;
        }

        var stamp = Math.Max(nowMs, (ClockOf(current) ?? 0) + 1);
        var field = current is null ? MakeField(value, stamp) : (JsonObject)current.DeepClone();
        field[ValueKey] = value?.DeepClone();
        field[ChangedKey] = stamp;
        return Replace(key, field);
    }

    public SavedRecord WithName(string name, long nowMs)
    {
        var named = With(NameKey, JsonValue.Create(name), nowMs);
        return Kind == KindNote ? named.With(RenamedKey, JsonValue.Create(true), nowMs) : named;
    }

    /// <summary>Changes a note's text. While the person has not named the note, its name follows the first line.</summary>
    public SavedRecord WithText(string text, long nowMs)
    {
        var changed = With(TextKey, JsonValue.Create(text), nowMs);
        return IsRenamed ? changed : changed.With(NameKey, JsonValue.Create(DerivedName(text)), nowMs);
    }

    public SavedRecord WithKeyword(string? keyword, long nowMs) => With(KeywordKey, keyword is null ? null : JsonValue.Create(keyword), nowMs);

    public SavedRecord WithGroup(string? group, long nowMs) =>
        With(GroupKey, group?.Trim() is { Length: > 0 } trimmed ? JsonValue.Create(trimmed) : null, nowMs);

    /// <summary>A meeting that has ended: when it ended, who spoke, and whether its transcript is kept.</summary>
    public SavedRecord WithRecording(long endedAtMs, IEnumerable<SavedSpeaker> speakers, bool hasTranscript, long nowMs) =>
        With(EndedKey, JsonValue.Create(endedAtMs), nowMs)
            .With(SpeakersKey, SpeakersJson(speakers), nowMs)
            .With(HasTranscriptKey, JsonValue.Create(hasTranscript), nowMs);

    /// <summary>The notes of a meeting: its summary, what was decided and what is to be done.</summary>
    public SavedRecord WithNotes(string summary, IEnumerable<string> decisions, IEnumerable<SavedTodo> todos, long nowMs) =>
        With(SummaryKey, JsonValue.Create(TextLimits.CutToBytes(summary, MaxSummaryBytes)), nowMs)
            .With(DecisionsKey, DecisionsJson(decisions), nowMs)
            .With(TodosKey, TodosJson(todos), nowMs);

    public SavedRecord WithAudio(long nowMs) => With(HasAudioKey, JsonValue.Create(true), nowMs);

    public SavedRecord WithTranscript(string transcript, long nowMs) =>
        With(TranscriptKey, JsonValue.Create(TextLimits.CutToBytes(transcript, MaxTranscriptBytes)), nowMs);

    public SavedRecord WithKept(bool kept, long nowMs) => With(KeptKey, JsonValue.Create(kept), nowMs);

    public SavedRecord WithReadIndex(int index, long nowMs) => With(ReadIndexKey, JsonValue.Create(Math.Max(index, 0)), nowMs);

    public SavedRecord WithOpened(long nowMs) => With(OpenedKey, JsonValue.Create(nowMs), nowMs);

    public SavedRecord WithDismissed(long nowMs) => With(DismissedKey, JsonValue.Create(nowMs), nowMs);

    /// <summary>Deleting keeps every change time and empties the values. A deleted record names no files.</summary>
    public SavedRecord Deleted(long nowMs)
    {
        if (IsDeleted)
        {
            return this;
        }

        var stamp = Math.Max(nowMs, NewestChange + 1);
        var emptied = new JsonObject();
        foreach (var (key, value) in Item)
        {
            if (key == DeletedKey || !IsField(value))
            {
                emptied[key] = value?.DeepClone();
            }
            else if (key == NameKey)
            {
                emptied[key] = MakeField(JsonValue.Create(""), ClockOf(value) ?? stamp);
            }
            else
            {
                emptied[key] = MakeField(null, ClockOf(value) ?? stamp);
            }
        }

        emptied[DeletedKey] = MakeField(JsonValue.Create(true), stamp);
        return new SavedRecord(Id, emptied);
    }

    /// <summary>Undo for a delete: puts back the fields the original had and starts a new generation.</summary>
    public SavedRecord RestoredFrom(SavedRecord original, long nowMs)
    {
        var stamp = Math.Max(nowMs, NewestChange + 1);
        var restored = (JsonObject)Item.DeepClone();
        foreach (var (key, value) in original.Item)
        {
            if (IsField(value))
            {
                restored[key] = value!.DeepClone();
            }
        }

        restored[DeletedKey] = MakeField(JsonValue.Create(false), stamp);
        return new SavedRecord(Id, restored);
    }

    // Making records

    public static SavedRecord Note(string id, string text, long nowMs, string? name = null, string? group = null, string? keyword = null, string? deviceOrigin = null, string? deviceName = null)
    {
        var item = Start(KindNote, name ?? DerivedName(text), group, keyword, nowMs, deviceOrigin, deviceName);
        item[TextKey] = MakeField(JsonValue.Create(text), nowMs);
        item[RenamedKey] = MakeField(JsonValue.Create(name is not null), nowMs);
        return new SavedRecord(id, item);
    }

    public static SavedRecord Page(string id, string address, string title, bool hasText, long nowMs, string? group = null, string? keyword = null, string? deviceOrigin = null, string? deviceName = null)
    {
        var shownTitle = TextLimits.Cut(title, MaxTitleCharacters);
        var item = Start(KindPage, TextLimits.Cut(shownTitle.Length > 0 ? shownTitle : address, MaxNameCharacters), group, keyword, nowMs, deviceOrigin, deviceName);
        item[AddressKey] = MakeField(JsonValue.Create(address), nowMs);
        item[TitleKey] = MakeField(JsonValue.Create(shownTitle), nowMs);
        item[ReadIndexKey] = MakeField(JsonValue.Create(0), nowMs);
        item[HasTextKey] = MakeField(JsonValue.Create(hasText), nowMs);
        return new SavedRecord(id, item);
    }

    public static SavedRecord Meeting(string id, string name, long startedAtMs, long nowMs, string? group = null, string? deviceOrigin = null, string? deviceName = null)
    {
        var item = Start(KindMeeting, name, group, null, nowMs, deviceOrigin, deviceName);
        item[StartedKey] = MakeField(JsonValue.Create(startedAtMs), nowMs);
        item[EndedKey] = MakeField(null, nowMs);
        item[SpeakersKey] = MakeField(new JsonArray(), nowMs);
        item[SummaryKey] = MakeField(JsonValue.Create(""), nowMs);
        item[DecisionsKey] = MakeField(new JsonArray(), nowMs);
        item[TodosKey] = MakeField(new JsonArray(), nowMs);
        item[HasTranscriptKey] = MakeField(JsonValue.Create(false), nowMs);
        return new SavedRecord(id, item);
    }

    /// <param name="sha256">64 lowercase hex digits of the file.</param>
    /// <param name="kept">True for a Saved file and false for a file clip.</param>
    public static SavedRecord File(string id, string fileName, string mimeType, long size, string sha256, string origin, bool kept, long nowMs, string? group = null, string? deviceOrigin = null, string? deviceName = null)
    {
        var shownName = TextLimits.Cut(fileName, MaxFileNameCharacters);
        var item = Start(KindFile, shownName, group, null, nowMs, deviceOrigin, deviceName);
        item["fileName"] = shownName;
        item["type"] = mimeType.Length > 0 ? mimeType : OctetStream;
        item["size"] = size;
        item["sha256"] = sha256;
        item["origin"] = origin;
        item[KeptKey] = MakeField(JsonValue.Create(kept), nowMs);
        return new SavedRecord(id, item);
    }

    public static SavedRecord Voice(string id, string name, long durationMs, string mime, string? transcript, long nowMs, string? group = null, string? deviceOrigin = null, string? deviceName = null)
    {
        var item = Start(KindVoice, TextLimits.Cut(name, MaxNameCharacters), group, null, nowMs, deviceOrigin, deviceName);
        item[DurationKey] = Math.Max(durationMs, 0);
        item[MimeKey] = mime;
        if (!string.IsNullOrEmpty(transcript))
        {
            item[TranscriptKey] = MakeField(JsonValue.Create(TextLimits.CutToBytes(transcript, MaxTranscriptBytes)), nowMs);
        }

        return new SavedRecord(id, item);
    }

    public static JsonArray SpeakersJson(IEnumerable<SavedSpeaker> speakers) =>
        new(speakers.Take(MaxSpeakers).Select(static speaker => (JsonNode?)new JsonObject { ["id"] = speaker.Id, ["name"] = speaker.Name }).ToArray());

    public static JsonArray DecisionsJson(IEnumerable<string> decisions) =>
        new(decisions.Take(MaxDecisions).Select(static decision => (JsonNode?)JsonValue.Create(TextLimits.Cut(decision, MaxDecisionCharacters))).ToArray());

    public static JsonArray TodosJson(IEnumerable<SavedTodo> todos) =>
        new(todos.Take(MaxTodos).Select(static todo =>
        {
            var fields = new JsonObject { ["id"] = todo.Id, ["text"] = TextLimits.Cut(todo.Text, MaxTodoCharacters), ["done"] = todo.Done };
            if (todo.Owner is not null)
            {
                fields["owner"] = todo.Owner;
            }

            if (todo.Due is long due)
            {
                fields["due"] = due;
            }

            return (JsonNode?)fields;
        }).ToArray());

    /// <summary>The first non-empty line, cut to the name limit. A note with no text is called "Note".</summary>
    public static string DerivedName(string text)
    {
        foreach (var line in text.Split('\n'))
        {
            var trimmed = line.Trim();
            if (trimmed.Length > 0)
            {
                return TextLimits.Cut(trimmed, MaxNameCharacters);
            }
        }

        return DefaultNoteName;
    }

    // Merging

    /// <summary>
    /// The record two devices agree on. A delete or an undo starts a new generation, and fields merge only within one
    /// generation: the larger change time wins, and an equal time takes the larger JSON text.
    /// </summary>
    public static SavedRecord Reconcile(SavedRecord a, SavedRecord b)
    {
        var aDeleted = a.DeletedField();
        var bDeleted = b.DeletedField();
        var baseRecord = FieldWins(aDeleted, bDeleted) ? a : b;
        var merged = (JsonObject)baseRecord.Item.DeepClone();
        merged[CreatedKey] = Math.Min(a.CreatedAt, b.CreatedAt);
        var keys = a.Item.Select(static pair => pair.Key).Concat(b.Item.Select(static pair => pair.Key)).Distinct(StringComparer.Ordinal).ToArray();
        if (SameValue(aDeleted, bDeleted))
        {
            foreach (var key in keys)
            {
                var left = a.Item[key];
                var right = b.Item[key];
                if (left is null)
                {
                    merged[key] = right?.DeepClone();
                }
                else if (right is null)
                {
                    merged[key] = left.DeepClone();
                }
                else if (IsField(left) && IsField(right))
                {
                    merged[key] = (FieldWins((JsonObject)left, (JsonObject)right) ? left : right).DeepClone();
                }
                else if (!IsField(left) && !IsField(right))
                {
                    merged[key] = (Precedes(left, right) ? right : left).DeepClone();
                }
            }
        }
        else
        {
            // Another generation: only the keys that have no clock merge, and the larger value wins.
            foreach (var key in keys)
            {
                var left = a.Item[key];
                var right = b.Item[key];
                if (left is null || right is null || IsField(left) || IsField(right) || key is KindKey or CreatedKey)
                {
                    continue;
                }

                merged[key] = (Precedes(left, right) ? right : left).DeepClone();
            }
        }

        return new SavedRecord(a.Id, merged);
    }

    /// <summary>Whether two records hold exactly the same item.</summary>
    public bool SameAs(SavedRecord other) => string.Equals(Id, other.Id, StringComparison.Ordinal) && string.Equals(CanonicalJson.Serialize(Item), CanonicalJson.Serialize(other.Item), StringComparison.Ordinal);

    // Reading fields

    private SavedRecord Replace(string key, JsonNode field)
    {
        var next = (JsonObject)Item.DeepClone();
        next[key] = field;
        return new SavedRecord(Id, next);
    }

    private JsonObject? FieldObject(string key) => Item[key] is JsonObject candidate && IsField(candidate) ? candidate : null;

    private JsonNode? FieldValue(string key) => FieldObject(key)?[ValueKey];

    private string? Text(string key) => FieldValue(key) is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private bool? Bool(string key) => FieldValue(key) is JsonValue value && value.TryGetValue<bool>(out var flag) ? flag : null;

    private long? Long(string key) => NumberOf(FieldValue(key));

    private JsonArray ListOf(string key) => FieldValue(key) as JsonArray ?? [];

    private string? Attribute(string key) => Item[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private long? LongAttribute(string key) => NumberOf(Item[key]);

    private static string? Str(JsonObject source, string key) => source[key] is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    private JsonObject DeletedField() => FieldObject(DeletedKey) ?? MakeField(JsonValue.Create(false), CreatedAt);

    private static bool IsField(JsonNode? node) => node is JsonObject candidate && ClockOf(candidate) is not null && candidate.ContainsKey(ValueKey);

    private static long? ClockOf(JsonNode? node) => node is JsonObject candidate ? NumberOf(candidate[ChangedKey]) : null;

    /// <summary>A whole number from a node, whether it was read from JSON or made in memory as an int or a long.</summary>
    private static long? NumberOf(JsonNode? node)
    {
        if (node is not JsonValue value)
        {
            return null;
        }

        if (value.TryGetValue<long>(out var wide))
        {
            return wide;
        }

        return value.TryGetValue<int>(out var narrow) ? narrow : null;
    }

    private static JsonObject MakeField(JsonNode? value, long changedAt) => new() { [ValueKey] = value?.DeepClone(), [ChangedKey] = changedAt };

    private static bool SameValue(JsonNode? a, JsonNode? b) => string.Equals(CanonicalJson.Serialize(a), CanonicalJson.Serialize(b), StringComparison.Ordinal);

    /// <summary>True when a beats b: the larger change time, and on an equal time the larger JSON text.</summary>
    private static bool FieldWins(JsonObject a, JsonObject b)
    {
        var aClock = ClockOf(a) ?? 0;
        var bClock = ClockOf(b) ?? 0;
        return aClock != bClock ? aClock > bClock : !Precedes(a[ValueKey], b[ValueKey]);
    }

    /// <summary>Orders two values by their UTF-8 text with sorted keys and no spaces.</summary>
    private static bool Precedes(JsonNode? a, JsonNode? b) =>
        Utf8StringComparer.Instance.Compare(CanonicalJson.Serialize(b), CanonicalJson.Serialize(a)) > 0;

    private static JsonObject Start(string kind, string name, string? group, string? keyword, long nowMs, string? deviceOrigin, string? deviceName)
    {
        var item = new JsonObject { [KindKey] = kind, [CreatedKey] = nowMs };
        if (deviceOrigin is not null)
        {
            item["deviceOrigin"] = deviceOrigin;
        }

        if (deviceName is not null)
        {
            item["deviceName"] = ShortenedToBytes(deviceName);
        }

        item[NameKey] = MakeField(JsonValue.Create(name), nowMs);
        item[KeywordKey] = MakeField(keyword is null ? null : JsonValue.Create(keyword), nowMs);
        item[GroupKey] = MakeField(group?.Trim() is { Length: > 0 } trimmed ? JsonValue.Create(trimmed) : null, nowMs);
        item[DeletedKey] = MakeField(JsonValue.Create(false), nowMs);
        return item;
    }

    private static string ShortenedToBytes(string text)
    {
        var result = text;
        while (Encoding.UTF8.GetByteCount(result) > MaxDeviceNameBytes)
        {
            result = TextLimits.DropLast(result);
        }

        return result;
    }
}
