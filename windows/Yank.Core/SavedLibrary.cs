// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>
/// The saved library on this device: notes, pages, meetings and files. Records live in the database as the JSON item they sync
/// as, under one local scope that does not depend on an account, and their content lives in the file store. Signing in does not
/// move anything: the sync pass pushes every record the account does not have yet.
/// </summary>
public sealed class SavedLibrary
{
    /// <summary>The scope the library's rows are kept under. Sync state is kept per account, the rows are not.</summary>
    public const string Scope = "";

    private const string DefaultFileName = "File";

    private readonly YankDatabase _database;
    private readonly string _deviceOrigin;

    public SavedLibrary(YankDatabase database, string deviceName)
    {
        _database = database;
        DeviceName = deviceName;
        _deviceOrigin = SyncCrypto.Hex(database.DeviceId());
        Files = new SavedFileStore(database.SavedFilesDirectory);
    }

    public SavedFileStore Files { get; }

    public string DeviceName { get; }

    public static long NowMillis() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public static string NewId() => SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize));

    public SavedRecord? Find(string id) =>
        _database.FindJsonRecord(Scope, SavedRecord.Collection, id) is { } row ? Decode(row) : null;

    /// <summary>Every item of a kind this build shows that has not been deleted.</summary>
    public IReadOnlyList<SavedRecord> All() =>
        _database.ListJsonRecords(Scope, SavedRecord.Collection)
            .Select(Decode)
            .OfType<SavedRecord>()
            .Where(static record => !record.IsDeleted && record.IsKnownKind)
            .ToArray();

    /// <summary>The group names in use by saved items, without the ones snippets use.</summary>
    public IReadOnlyList<string> Groups() =>
        All().Select(static record => record.Group).OfType<string>().Distinct(StringComparer.OrdinalIgnoreCase).Order(StringComparer.OrdinalIgnoreCase).ToArray();

    /// <summary>Writes a record that changed here. It goes up on the next sync pass.</summary>
    public void Put(SavedRecord record) =>
        _database.SaveJsonRecord(Scope, SavedRecord.Collection, record.Id, CanonicalJson.Serialize(record.ToEnvelopeItem()), dirty: true);

    /// <summary>Writes a record that came from the account. It is not pushed unless it differs from what the account has.</summary>
    public void PutMerged(SavedRecord record, bool dirty) =>
        _database.SaveJsonRecord(Scope, SavedRecord.Collection, record.Id, CanonicalJson.Serialize(record.ToEnvelopeItem()), dirty);

    public SavedRecord SaveNote(string text, string? group = null)
    {
        var record = SavedRecord.Note(NewId(), TextLimits.CutToBytes(text, SavedRecord.MaxNoteBytes), NowMillis(), group: group, deviceOrigin: _deviceOrigin, deviceName: DeviceName);
        Put(record);
        return record;
    }

    /// <summary>Keeps a meeting that was recorded on this device. <paramref name="id"/> is the one its audio file is named after.</summary>
    public SavedRecord SaveMeeting(string id, string name, long startedAtMs, long endedAtMs, IReadOnlyList<SavedSpeaker> speakers, string transcriptJson)
    {
        var hasTranscript = transcriptJson.Length > 0;
        if (hasTranscript)
        {
            Files.AddText(id, SavedRecord.FileTranscript, transcriptJson);
        }

        var now = NowMillis();
        var record = SavedRecord.Meeting(id, TextLimits.Cut(name, SavedRecord.MaxNameCharacters), startedAtMs, now, deviceOrigin: _deviceOrigin, deviceName: DeviceName)
            .WithRecording(endedAtMs, speakers, hasTranscript, now);
        Put(record);
        return record;
    }

    /// <summary>Keeps the recording of a meeting as its content file and marks the meeting as having audio. Returns null when the item is not a live meeting.</summary>
    public SavedRecord? SetMeetingAudio(string id, string audioPath)
    {
        if (Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindMeeting })
        {
            return null;
        }

        using (var source = new FileStream(audioPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            Files.Add(id, SavedRecord.FileContent, source);
        }

        if (Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindMeeting } record)
        {
            Files.Remove(id);
            return null;
        }

        var changed = record.WithAudio(NowMillis());
        Put(changed);
        return changed;
    }

    public SavedRecord SaveVoice(string name, long durationMs, string mime, string audioPath, string? transcript)
    {
        var id = NewId();
        using (var source = new FileStream(audioPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            Files.Add(id, SavedRecord.FileContent, source);
        }

        var record = SavedRecord.Voice(id, name, durationMs, mime, transcript, NowMillis(), deviceOrigin: _deviceOrigin, deviceName: DeviceName);
        Put(record);
        return record;
    }

    public SavedRecord? SetVoiceTranscript(string id, string transcript)
    {
        if (transcript.Trim().Length == 0 || Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindVoice } record)
        {
            return null;
        }

        var changed = record.WithTranscript(transcript, NowMillis());
        Put(changed);
        return changed;
    }

    /// <summary>Sets what a meeting's notes say. Returns the changed record, or null when the item is not a live meeting.</summary>
    public SavedRecord? SetMeetingNotes(string id, string summary, IReadOnlyList<string> decisions, IReadOnlyList<SavedTodo> todos)
    {
        if (Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindMeeting } record)
        {
            return null;
        }

        var changed = record.WithNotes(summary, decisions, todos, NowMillis());
        Put(changed);
        return changed;
    }

    /// <summary>Adds a note that came through the inbox, under the id of the inbox item. False when the item is already here.</summary>
    public bool ImportNote(string id, string text, long whenMs)
    {
        var body = TextLimits.CutToBytes(text, SavedRecord.MaxNoteBytes);
        if (body.Trim().Length == 0 || Find(id) is not null
            || All().Any(record => record.Kind == SavedRecord.KindNote && string.Equals(record.NoteText, body, StringComparison.Ordinal)))
        {
            return false;
        }

        Put(SavedRecord.Note(id, body, whenMs, deviceOrigin: _deviceOrigin, deviceName: DeviceName));
        return true;
    }

    /// <summary>True when the trimmed address is an http or https address that fits the address cap.</summary>
    public static bool IsWebAddress(string trimmed) =>
        Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) && (uri.Scheme is "http" or "https") && TextLimits.Count(trimmed) <= SavedRecord.MaxAddressCharacters;

    /// <summary>
    /// Adds a page that came through the inbox, under the id of the inbox item, with its readable text when it sent some.
    /// False when the item is already here, or the page was saved before, or the address is not a web address.
    /// </summary>
    public bool ImportPage(string id, string address, string title, string? text, long whenMs)
    {
        var trimmed = address.Trim();
        if (!IsWebAddress(trimmed)
            || Find(id) is not null
            || All().Any(record => record.Kind == SavedRecord.KindPage && string.Equals(record.Address, trimmed, StringComparison.Ordinal)))
        {
            return false;
        }

        var body = text is null ? "" : TextLimits.CutToBytes(text, SavedRecord.MaxPageTextBytes);
        var hasText = body.Trim().Length > 0;
        if (hasText)
        {
            Files.AddText(id, SavedRecord.FileText, body);
        }

        Put(SavedRecord.Page(id, trimmed, title, hasText, whenMs, deviceOrigin: _deviceOrigin, deviceName: DeviceName));
        return true;
    }

    public SavedRecord? ChangeNote(string id, string text)
    {
        if (Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindNote } record)
        {
            return null;
        }

        var changed = record.WithText(TextLimits.CutToBytes(text, SavedRecord.MaxNoteBytes), NowMillis());
        Put(changed);
        return changed;
    }

    /// <summary>Saves a web page. The text is kept as a file of the item and read in the reader.</summary>
    public SavedRecord SavePage(string address, string title, string text)
    {
        var id = NewId();
        var body = TextLimits.CutToBytes(text, SavedRecord.MaxPageTextBytes);
        var hasText = body.Trim().Length > 0;
        if (hasText)
        {
            Files.AddText(id, SavedRecord.FileText, body);
        }

        var record = SavedRecord.Page(id, TextLimits.Cut(address, SavedRecord.MaxAddressCharacters), title, hasText, NowMillis(), deviceOrigin: _deviceOrigin, deviceName: DeviceName);
        Put(record);
        return record;
    }

    /// <summary>
    /// Takes a file into the library. The same file saved twice is one item: the existing one is kept, and made kept when asked.
    /// </summary>
    public SavedRecord SaveFile(string sourcePath, string mimeType, string origin, bool kept)
    {
        using var source = new FileStream(sourcePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        return SaveContent(source, Path.GetFileName(sourcePath), mimeType, origin, kept);
    }

    public SavedRecord SaveContent(Stream source, string name, string mimeType, string origin, bool kept)
    {
        var id = NewId();
        var stored = Files.Add(id, SavedRecord.FileContent, source);
        var existing = All().FirstOrDefault(record => record.Kind == SavedRecord.KindFile && string.Equals(record.Sha256, stored.Sha256, StringComparison.Ordinal));
        if (existing is not null)
        {
            Files.Remove(id);
            if (!kept || existing.IsKept)
            {
                return existing;
            }

            var promoted = existing.WithKept(true, NowMillis());
            Put(promoted);
            return promoted;
        }

        var record = SavedRecord.File(id, name.Length > 0 ? name : DefaultFileName, mimeType, stored.Length, stored.Sha256, origin, kept, NowMillis(), deviceOrigin: _deviceOrigin, deviceName: DeviceName);
        Put(record);
        return record;
    }

    public SavedRecord? Rename(string id, string name) => Change(id, record => record.WithName(TextLimits.Cut(name.Trim(), SavedRecord.MaxNameCharacters), NowMillis()));

    public SavedRecord? SetGroup(string id, string? group) => Change(id, record => record.WithGroup(group, NowMillis()));

    public SavedRecord? SetKeyword(string id, string? keyword) =>
        Change(id, record => record.WithKeyword(string.IsNullOrWhiteSpace(keyword) ? null : keyword.Trim(), NowMillis()));

    public SavedRecord? SetReadIndex(string id, int index) => Change(id, record => record.WithReadIndex(index, NowMillis()));

    public SavedRecord? MarkOpened(string id) =>
        Find(id) is { IsDeleted: false, OpenedAt: null } ? Change(id, record => record.WithOpened(NowMillis())) : null;

    public SavedRecord? Dismiss(string id) => Change(id, record => record.WithDismissed(NowMillis()));

    /// <summary>Marks a file clip as kept, so "Keep clips for" no longer removes it.</summary>
    public SavedRecord? Keep(string id) => Change(id, record => record.WithKept(true, NowMillis()));

    /// <summary>Deletes an item. Its content stays until the next purge, so Undo can bring the item back. Returns the item as it was.</summary>
    public SavedRecord? Delete(string id)
    {
        if (Find(id) is not { IsDeleted: false } record)
        {
            return null;
        }

        Put(record.Deleted(NowMillis()));
        return record;
    }

    /// <summary>
    /// Deletes the file clips older than the cutoff. A kept file stays, and so does one dropped on Yank, which "Keep clips for" never
    /// removes. Returns how many were deleted.
    /// </summary>
    public int DeleteExpiredFileClips(long cutoffMillis)
    {
        var expired = All().Where(record => record.IsFileClip && record.Origin != SavedRecord.OriginShelf && record.CreatedAt < cutoffMillis).ToArray();
        foreach (var record in expired)
        {
            Delete(record.Id);
        }

        return expired.Length;
    }

    /// <summary>Removes the content of every deleted item. Run at start, when Undo is no longer possible.</summary>
    public void PurgeDeleted()
    {
        foreach (var row in _database.ListJsonRecords(Scope, SavedRecord.Collection))
        {
            if (Decode(row) is { IsDeleted: true } record)
            {
                Files.Remove(record.Id);
            }
        }
    }

    /// <summary>Puts a deleted item back, with the content it had.</summary>
    public SavedRecord? Restore(SavedRecord original)
    {
        if (Find(original.Id) is not { IsDeleted: true } deleted)
        {
            return null;
        }

        var restored = deleted.RestoredFrom(original, NowMillis());
        Put(restored);
        return restored;
    }

    private SavedRecord? Change(string id, Func<SavedRecord, SavedRecord> change)
    {
        if (Find(id) is not { IsDeleted: false } record)
        {
            return null;
        }

        var changed = change(record);
        if (!ReferenceEquals(changed, record))
        {
            Put(changed);
        }

        return changed;
    }

    private static SavedRecord? Decode(JsonRecordRow row) =>
        JsonNode.Parse(row.Json) is JsonObject envelope && envelope[SavedRecord.ItemKey] is JsonObject item ? SavedRecord.FromItem(row.Id, item) : null;
}
