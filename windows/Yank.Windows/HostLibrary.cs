// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Collections.Concurrent;
using System.Globalization;
using Yank.Core;

namespace Yank.Windows;

/// <summary>One to-do of a meeting: its words, whether it is done, and who it is for and the day it is due, such as "You · Fri".</summary>
internal sealed record ReaderTodo(string Text, bool Done, string Detail);

/// <summary>A meeting as the reader shows it: its notes in sections, the same notes as text to copy, and its transcript as lines.</summary>
internal sealed record MeetingNotes(string Summary, IReadOnlyList<string> Decisions, IReadOnlyList<ReaderTodo> Todos, string NotesText, IReadOnlyList<string> Transcript)
{
    public bool IsEmpty => Summary.Length == 0 && Decisions.Count == 0 && Todos.Count == 0;
}

/// <summary>
/// What the panel's reader shows: a saved page, the notes of a meeting, a voice memo's transcript or a PDF. <paramref name="Meta"/> goes under a page's title and after a
/// meeting's name; <paramref name="Trailing"/> is the group and length at the right of the title row. <paramref name="PdfPath"/> is a PDF on this PC, drawn page by page.
/// </summary>
internal sealed record ReaderContent(string Id, string Title, string Meta, IReadOnlyList<string> Paragraphs, int StartIndex, string? Address, bool CanSummarise, bool CanReadAloud, string Trailing = "", MeetingNotes? Notes = null, string? PdfPath = null);

/// <summary>The saved library as the panel uses it: notes, pages, meetings and files.</summary>
internal sealed partial class Host
{
    private const int WordsPerMinute = 220;
    private const int MaxPreviewCharacters = 4000;
    private const string NewNoteTitle = "New note";

    /// <summary>The stream Windows reads to know a file came from outside this computer, so SmartScreen and Office Protected View check it.</summary>
    private const string InternetZoneStream = ":Zone.Identifier";
    private const string InternetZoneMark = "[ZoneTransfer]\r\nZoneId=3\r\n";

    /// <summary>
    /// The only kinds of file Yank opens: pictures, documents without macros, sound and video. Anything else, which includes every
    /// type that can start a program or run a script when opened, is shown in File Explorer and never started from Yank.
    /// </summary>
    private static readonly HashSet<string> OpenableExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp", ".heic", ".tif", ".tiff",
        ".pdf", ".txt", ".md", ".csv", ".docx", ".xlsx", ".pptx",
        ".mp3", ".m4a", ".wav", ".flac", ".ogg", ".mp4", ".mov", ".mkv", ".webm",
    };

    private readonly record struct PageLength(long Changed, int Minutes);

    private readonly ConcurrentDictionary<string, PageLength> _pageMinutes = new(StringComparer.Ordinal);
    private int _measuringPages;
    private SavedLibrary? _savedItems;

    /// <summary>A page or a meeting was asked to be read. The panel shows it in its reader.</summary>
    public event Action<Entry>? ReadRequested;

    private NoteView? _note;

    public SavedLibrary SavedItems => _savedItems ??= new SavedLibrary(Database, DeviceNames.Normalize(null));

    private void NoteOpened(string id)
    {
        if (SavedItems.MarkOpened(id) is not null)
        {
            ForgetDigest();
            ScheduleSync();
        }
    }

    private IReadOnlyList<SavedRecord> SavedSnapshot() => Lock.IsLocked ? [] : SavedItems.All();

    /// <summary>Removes what an earlier run left behind: the content of deleted items and the copies made to open files.</summary>
    private void CleanSavedLeftovers()
    {
        try
        {
            SavedItems.PurgeDeleted();
            if (Directory.Exists(Paths.OpenedDirectory))
            {
                Directory.Delete(Paths.OpenedDirectory, recursive: true);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("Saved", ex);
        }
    }

    public void NewNote()
    {
        OpenNote(null, "", NewNoteTitle);
    }

    private void OpenNote(string? id, string text, string title) =>
        ShowPage((_note ??= new NoteView(this)).Open(id, text, title));

    /// <summary>Saves the text of a note, making the note when it has no id yet.</summary>
    public SavedRecord? SaveNote(string? id, string text)
    {
        var plain = text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        var saved = id is null ? SavedItems.SaveNote(plain) : SavedItems.ChangeNote(id, plain);
        if (saved is not null)
        {
            AfterLocalChange();
        }

        return saved;
    }

    public string GroupOf(Entry entry) => SavedItems.Find(entry.Payload)?.Group ?? "";

    /// <summary>Opens a web address from a saved page, and nothing else.</summary>
    public void OpenAddress(string address)
    {
        if (IsWebAddress(address))
        {
            Open(address);
            HidePanels();
        }
    }

    public void FlushNote() => _note?.Flush();

    /// <summary>What the preview shows for a saved item: a note's text, a page's first lines, a meeting's summary.</summary>
    private string SavedPreview(string id)
    {
        if (SavedItems.Find(id) is not { IsDeleted: false } record)
        {
            return "";
        }

        return record.Kind switch
        {
            SavedRecord.KindNote => record.NoteText,
            SavedRecord.KindPage => record.HasText && SavedItems.Files.ReadText(id, SavedRecord.FileText) is { } text ? TextLimits.Cut(text, MaxPreviewCharacters) : "",
            SavedRecord.KindMeeting => record.Summary,
            SavedRecord.KindVoice => record.Transcript ?? "",
            _ => "",
        };
    }

    /// <summary>
    /// The content for the reader when the entry is a page, a meeting or a PDF, fetched from the account when it is not here yet. A voice memo
    /// shows its transcript only when the person asked to read it: pressing Enter on a memo plays it.
    /// </summary>
    public async Task<ReaderContent?> ReaderFor(Entry entry, bool explicitRead)
    {
        if (Lock.IsLocked || entry.Kind != EntryKind.Saved || SavedItems.Find(entry.Payload) is not { IsDeleted: false } record)
        {
            return null;
        }

        Lock.RecordActivity();
        try
        {
            switch (record.Kind)
            {
                case SavedRecord.KindPage:
                {
                    Database.NoteUse(entry.Id, NowSeconds());
                    NoteOpened(record.Id);
                    var text = record.HasText ? await ReadSavedTextAsync(record, SavedRecord.FileText).ConfigureAwait(true) : "";
                    var paragraphs = ReaderText.Paragraphs(text);
                    if (paragraphs.Count == 0)
                    {
                        paragraphs = [record.Address ?? record.DisplayName];
                    }

                    return new ReaderContent(record.Id, record.DisplayName, PageMeta(record, text), paragraphs, record.ReadIndex, record.Address, CanAskAgent, CanReadAloud: true, Trailing: record.Group ?? "");
                }

                case SavedRecord.KindMeeting:
                {
                    Database.NoteUse(entry.Id, NowSeconds());
                    NoteOpened(record.Id);
                    var notes = new MeetingNotes(
                        record.Summary,
                        record.Decisions,
                        record.Todos.Select(todo => new ReaderTodo(todo.Text, todo.Done, SavedWords.Detail(todo, record))).ToArray(),
                        SavedWords.NotesText(record),
                        await TranscriptLinesAsync(record).ConfigureAwait(true));
                    var trailing = string.Join(" · ", new[] { record.Group, SavedWords.MeetingMinutes(record) is int minutes ? minutes.ToString(CultureInfo.InvariantCulture) + " min" : null }.OfType<string>());
                    return new ReaderContent(record.Id, record.DisplayName, MeetingMeta(record), [], 0, null, CanAskAgent, CanReadAloud: false, trailing, notes);
                }

                case SavedRecord.KindVoice when explicitRead && ReaderText.Paragraphs(record.Transcript ?? "") is { Count: > 0 } spoken:
                    NoteOpened(record.Id);
                    return new ReaderContent(record.Id, record.DisplayName, VoiceMeta(record), spoken, 0, null, CanSummarise: false, CanReadAloud: false, Trailing: record.Group ?? "");

                case SavedRecord.KindFile when IsPdf(record):
                {
                    NoteOpened(record.Id);
                    var content = await SavedContentAsync(record, SavedRecord.FileContent).ConfigureAwait(true);
                    if (content is null)
                    {
                        ShowHud("This file is not on this PC yet.", undo: false);
                        return null;
                    }

                    var folder = Path.Combine(Paths.OpenedDirectory, record.Id);
                    Directory.CreateDirectory(folder);
                    var copy = Path.Combine(folder, PdfCopyName);
                    if (!File.Exists(copy) || new FileInfo(copy).Length != content.Length)
                    {
                        File.Copy(content.Path, copy, overwrite: true);
                    }

                    return new ReaderContent(record.Id, record.DisplayName, PdfMeta(record), [], 0, null, CanSummarise: false, CanReadAloud: false, Trailing: record.Group ?? "", PdfPath: copy);
                }

                default:
                    return null;
            }
        }
        catch (Exception ex)
        {
            Log.Write("Reader", ex);
            ShowHud(ex.Message, undo: false);
            return null;
        }
    }

    private static string PageMeta(SavedRecord record, string text)
    {
        var parts = new List<string>();
        if (Uri.TryCreate(record.Address, UriKind.Absolute, out var uri) && uri.Host.Length > 0)
        {
            parts.Add(uri.Host.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? uri.Host[4..] : uri.Host);
        }

        if (ReadMinutes(text) is int minutes)
        {
            parts.Add(minutes.ToString(CultureInfo.InvariantCulture) + " min read");
        }

        parts.Add("saved " + DateTimeOffset.FromUnixTimeMilliseconds(record.CreatedAt).LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture));
        return string.Join(" · ", parts);
    }

    /// <summary>How many minutes a text takes to read, or null when it has no words.</summary>
    private static int? ReadMinutes(string text)
    {
        var words = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
        return words > 0 ? Math.Max(1, (int)Math.Round(words / (double)WordsPerMinute)) : null;
    }

    /// <summary>
    /// The reading time of each saved page, for the words under its row. Pages not measured yet are measured in the background, once,
    /// and the panel is told when that is done, so building the list never waits for a file.
    /// </summary>
    private IReadOnlyDictionary<string, int> PageMinutes(IReadOnlyList<SavedRecord> items)
    {
        var minutes = new Dictionary<string, int>(StringComparer.Ordinal);
        List<(string Id, long Changed)>? unmeasured = null;
        foreach (var item in items)
        {
            if (item.Kind != SavedRecord.KindPage || !item.HasText)
            {
                continue;
            }

            var changed = item.NewestChange;
            if (_pageMinutes.TryGetValue(item.Id, out var known) && known.Changed == changed)
            {
                minutes[item.Id] = known.Minutes;
            }
            else
            {
                (unmeasured ??= []).Add((item.Id, changed));
            }
        }

        if (unmeasured is not null && Interlocked.CompareExchange(ref _measuringPages, 1, 0) == 0)
        {
            _ = Task.Run(() => MeasurePages(unmeasured));
        }

        return minutes;
    }

    private void MeasurePages(List<(string Id, long Changed)> pages)
    {
        var measured = false;
        try
        {
            foreach (var page in pages)
            {
                var text = SavedItems.Files.ReadText(page.Id, SavedRecord.FileText);
                if (text is not null && ReadMinutes(text) is int minutes)
                {
                    _pageMinutes[page.Id] = new PageLength(page.Changed, minutes);
                    measured = true;
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("Saved", ex);
        }
        finally
        {
            Volatile.Write(ref _measuringPages, 0);
        }

        if (measured)
        {
            _queue.TryEnqueue(() => Changed?.Invoke());
        }
    }

    private const string PdfCopyName = "document.pdf";
    private const string PdfExtension = ".pdf";

    private static bool IsPdf(SavedRecord record) =>
        string.Equals(Path.GetExtension(record.FileName ?? record.DisplayName), PdfExtension, StringComparison.OrdinalIgnoreCase);

    private static string PdfMeta(SavedRecord record) =>
        "saved " + DateTimeOffset.FromUnixTimeMilliseconds(record.CreatedAt).LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture)
        + (record.Size is long size ? " · " + FileSizes.Format(size) : "");

    private static string VoiceMeta(SavedRecord record) =>
        SavedWords.Detail(record, null) + " · saved " + DateTimeOffset.FromUnixTimeMilliseconds(record.CreatedAt).LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture);

    private static string MeetingMeta(SavedRecord record) =>
        record.StartedAt is long started
            ? DateTimeOffset.FromUnixTimeMilliseconds(started).LocalDateTime.ToString("ddd d MMM", CultureInfo.CurrentCulture)
            : "";

    private static IReadOnlyList<string> MeetingParagraphs(SavedRecord record)
    {
        var paragraphs = new List<string>();
        if (record.Summary.Length > 0)
        {
            paragraphs.Add(record.Summary);
        }

        paragraphs.AddRange(record.Decisions.Select(static decision => "Decision: " + decision));
        paragraphs.AddRange(record.Todos.Select(static todo => (todo.Done ? "Done: " : "To do: ") + todo.Text + (todo.Owner is { Length: > 0 } owner ? " (" + owner + ")" : "")));
        return paragraphs;
    }

    private async Task<string> ReadSavedTextAsync(SavedRecord record, string name)
    {
        var file = await SavedContentAsync(record, name).ConfigureAwait(true);
        return file is null ? "" : await File.ReadAllTextAsync(file.Path).ConfigureAwait(true);
    }

    /// <summary>The content of a saved item on this PC. It comes from the account when this PC does not have it yet.</summary>
    private async Task<SavedFile?> SavedContentAsync(SavedRecord record, string name) =>
        _engine is { } engine
            ? await engine.EnsureSavedFileAsync(record.Id, name, CancellationToken.None).ConfigureAwait(true)
            : SavedItems.Files.Find(record.Id, name);

    public void SetReadIndex(string id, int index)
    {
        if (SavedItems.Find(id) is { Kind: SavedRecord.KindPage } && SavedItems.SetReadIndex(id, index) is not null)
        {
            ScheduleSync();
        }
    }

    public void OpenSaved(string id, bool reveal)
    {
        if (SavedItems.Find(id) is not { IsDeleted: false } record)
        {
            return;
        }

        NoteOpened(record.Id);
        switch (record.Kind)
        {
            case SavedRecord.KindVoice when reveal:
                HidePanels();
                _ = OpenSavedFileAsync(record, reveal);
                break;
            case SavedRecord.KindVoice:
                ToggleVoice(record);
                break;
            case SavedRecord.KindNote:
                OpenNote(record.Id, record.NoteText, record.DisplayName);
                break;
            case SavedRecord.KindPage when IsWebAddress(record.Address):
                Open(record.Address!);
                HidePanels();
                break;
            case SavedRecord.KindFile:
                HidePanels();
                _ = OpenSavedFileAsync(record, reveal);
                break;
        }
    }

    private void OpenSavedFile(Entry entry, SavedRecord record)
    {
        if (IsPdf(record))
        {
            ReadRequested?.Invoke(entry);
        }
        else
        {
            OpenSaved(record.Id, reveal: false);
        }
    }

    private static bool IsWebAddress(string? address) => address is not null && SavedText.IsWebAddress(address);

    private async Task OpenSavedFileAsync(SavedRecord record, bool reveal)
    {
        try
        {
            var name = SafeFileName(record.FileName ?? record.DisplayName + (record.Kind == SavedRecord.KindVoice ? AudioExtensionOf(record.Mime) : ""));
            if (SavedItems.Files.Find(record.Id, SavedRecord.FileContent) is null)
            {
                ShowHud("Getting " + ShortTitle(name) + "…", undo: false);
            }

            var content = await SavedContentAsync(record, SavedRecord.FileContent).ConfigureAwait(true);
            if (content is null)
            {
                ShowHud("This file is not on this PC yet.", undo: false);
                return;
            }

            var folder = Path.Combine(Paths.OpenedDirectory, record.Id);
            Directory.CreateDirectory(folder);
            var copy = Path.Combine(folder, name);
            if (!File.Exists(copy) || new FileInfo(copy).Length != content.Length)
            {
                File.Copy(content.Path, copy, overwrite: true);
                MarkAsFromInternet(copy);
            }

            if (reveal || !OpenableExtensions.Contains(Path.GetExtension(name)))
            {
                Reveal(copy);
            }
            else
            {
                Open(copy);
            }
        }
        catch (Exception ex)
        {
            Log.Write("Saved file", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private static void MarkAsFromInternet(string path)
    {
        try
        {
            File.WriteAllText(path + InternetZoneStream, InternetZoneMark);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or NotSupportedException)
        {
            Log.Write("Saved file", ex);
        }
    }

    private static string SafeFileName(string name)
    {
        var clean = string.Concat(Path.GetFileName(name).Select(static c => Path.GetInvalidFileNameChars().Contains(c) ? '_' : c)).Trim().TrimEnd('.');
        return clean.Length > 0 ? clean : "File";
    }

    /// <summary>Renames a saved item and sets its keyword and group. Returns what is wrong, or null when it was saved.</summary>
    public string? EditSaved(Entry entry, string name, string keyword, string group)
    {
        if (SavedItems.Find(entry.Payload) is not { IsDeleted: false } record)
        {
            return "That item is gone.";
        }

        var title = name.Trim();
        if (title.Length == 0)
        {
            return "Give it a name.";
        }

        var key = keyword.Trim().TrimStart(';');
        if (key.Any(char.IsWhiteSpace))
        {
            return "A keyword has no spaces.";
        }

        if (key.Length > 0 && (Database.ListSnippets().Any(item => string.Equals(item.Keyword, key, StringComparison.OrdinalIgnoreCase))
            || SavedItems.All().Any(item => item.Id != record.Id && string.Equals(item.Keyword, key, StringComparison.OrdinalIgnoreCase))))
        {
            return $"Another Saved item already uses ;{key}.";
        }

        if (!string.Equals(title, record.DisplayName, StringComparison.Ordinal))
        {
            SavedItems.Rename(record.Id, title);
        }

        SavedItems.SetKeyword(record.Id, key);
        SavedItems.SetGroup(record.Id, group);
        AfterLocalChange();
        return null;
    }

    /// <summary>Turns a file clip into a Saved file, so it stays.</summary>
    private void KeepFile(string id)
    {
        if (SavedItems.Keep(id) is not null)
        {
            ShowHud("Saved", undo: false);
            AfterLocalChange();
        }
    }

    /// <summary>Files dropped on the panel become file clips. They are exempt from "Keep clips for" until the person saves them.</summary>
    public async Task DropFilesAsync(IReadOnlyList<string> paths)
    {
        try
        {
            var added = await Task.Run(() => paths.Select(path => SavedItems.SaveFile(path, FileTypes.MimeOf(path), SavedRecord.OriginShelf, kept: false)).ToArray());
            ShowHud(added.Length == 1 ? "Added “" + ShortTitle(added[0].DisplayName) + "”" : "Added " + added.Length.ToString(CultureInfo.InvariantCulture) + " files", undo: false);
            AfterLocalChange();
        }
        catch (Exception ex)
        {
            Log.Write("Drop", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    public void DeleteSaved(Entry entry)
    {
        if (SavedItems.Delete(entry.Payload) is not { } original)
        {
            return;
        }

        ArmUndo("Deleted “" + ShortTitle(entry.Title) + "”", UndoScope.Snippet, () =>
        {
            SavedItems.Restore(original);
            AfterLocalChange();
        });
        AfterLocalChange();
    }

    /// <summary>The actions of a saved item's row.</summary>
    private void AddSavedActions(List<RowAction> actions, Entry entry, Action rename)
    {
        if (SavedItems.Find(entry.Payload) is not { IsDeleted: false } record)
        {
            return;
        }

        switch (record.Kind)
        {
            case SavedRecord.KindNote:
                actions.Add(new RowAction { Title = "Open", Accelerator = "Enter", Run = () => OpenSaved(record.Id, reveal: false) });
                actions.Add(new RowAction { Title = "Copy", Run = () => CopyAndSay(record.NoteText) });
                break;
            case SavedRecord.KindPage:
                actions.Add(new RowAction { Title = "Read", Accelerator = "Enter", Run = () => ReadRequested?.Invoke(entry) });
                if (IsWebAddress(record.Address))
                {
                    actions.Add(new RowAction { Title = "Open in browser", Run = () => OpenSaved(record.Id, reveal: false) });
                    actions.Add(new RowAction { Title = "Copy link", Run = () => CopyAndSay(record.Address!) });
                }

                break;
            case SavedRecord.KindMeeting:
                actions.Add(new RowAction { Title = "Read", Accelerator = "Enter", Run = () => ReadRequested?.Invoke(entry) });
                break;
            case SavedRecord.KindVoice:
                actions.Add(new RowAction { Title = IsPlayingVoice(record.Id) ? "Stop" : "Play", Accelerator = "Enter", Run = () => ToggleVoice(record) });
                if (!string.IsNullOrWhiteSpace(record.Transcript))
                {
                    actions.Add(new RowAction { Title = "Read transcript", Run = () => ReadRequested?.Invoke(entry) });
                    actions.Add(new RowAction { Title = "Copy transcript", Run = () => CopyAndSay(record.Transcript!) });
                }

                actions.Add(new RowAction { Title = "Show in File Explorer", Accelerator = "Ctrl+Enter", Run = () => OpenSaved(record.Id, reveal: true) });
                break;
            case SavedRecord.KindFile:
                actions.Add(new RowAction { Title = IsPdf(record) ? "Read" : "Open", Accelerator = "Enter", Run = () => OpenSavedFile(entry, record) });
                if (IsPdf(record))
                {
                    actions.Add(new RowAction { Title = "Open in PDF app", Run = () => OpenSaved(record.Id, reveal: false) });
                }

                if (record.IsFileClip)
                {
                    actions.Add(new RowAction { Title = "Save", Run = () => KeepFile(record.Id) });
                }

                actions.Add(new RowAction { Title = "Show in File Explorer", Accelerator = "Ctrl+Enter", Run = () => OpenSaved(record.Id, reveal: true) });
                break;
        }

        var choices = AgentChoices();
        foreach (var agent in choices)
        {
            var choice = agent;
            var named = choice == ChosenAgent && choices.Count == 1 ? "" : " with " + choice.Title;
            if (record.Kind is SavedRecord.KindNote or SavedRecord.KindPage or SavedRecord.KindMeeting or SavedRecord.KindVoice)
            {
                actions.Add(new RowAction { Title = "Summarise" + named, Run = () => SummariseSaved(record.Id, choice) });
            }

            if (record.Kind != SavedRecord.KindMeeting)
            {
                actions.Add(new RowAction { Title = "Suggest a group" + named, Run = () => SuggestGroup(record.Id, choice) });
            }
        }

        foreach (var agent in HandOffAgents)
        {
            var target = agent;
            actions.Add(new RowAction { Title = "Send to " + target.Title, Run = () => HandOffSaved(record.Id, target) });
        }

        actions.Add(new RowAction { Title = "Rename…", Run = rename });
        actions.Add(new RowAction { Title = "Delete", Accelerator = "Shift+Del", Danger = true, Run = () => DeleteSaved(entry) });
    }
}
