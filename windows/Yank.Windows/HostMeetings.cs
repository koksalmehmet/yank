// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;

namespace Yank.Windows;

/// <summary>
/// Meetings: Yank listens to the microphone and the speakers, writes the speech down on this computer, tells speakers apart, and keeps
/// the transcript as a saved meeting. The audio stays here until the person deletes the meeting.
/// </summary>
internal sealed partial class Host
{
    private const string KeyOfferCalls = "offerCalls";
    private const int CallCheckSeconds = 15;
    private const int CalendarLeadMinutes = 15;
    private const int CalendarLookAheadMinutes = 5;
    private const string MeetingsFolder = "meetings";
    private const string AudioExtension = ".wav";
    private const string EncodedAudioExtension = ".m4a";
    private const string SpeakerPrefix = "S";
    private const string MeetingToast = "meeting";
    private const string NotTranscribed = "Not transcribed";

    private MeetingSession? _meeting;
    private MeetingSession? _finishingMeeting;
    private MeetingLiveView? _meetingLive;
    private bool _meetingStarting;
    private string _meetingId = "";
    private string _meetingTitle = "";
    private long _meetingStartedAt;
    private string? _offeredCall;
    private bool? _offerCalls;

    /// <summary>Whether Yank offers to record when a call starts. A setting of this computer.</summary>
    public bool OfferCalls => _offerCalls ??= Database.GetSetting(KeyOfferCalls) != "0";

    public bool MeetingRunning => _meeting is not null;

    public void SetOfferCalls(bool offer)
    {
        Database.SetSetting(KeyOfferCalls, offer ? "1" : "0");
        _offerCalls = offer;
        _offeredCall = null;
        Changed?.Invoke();
    }

    private void StartCallWatch()
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(CallCheckSeconds) };
        timer.Tick += (_, _) => OfferToRecordCall();
        timer.Start();
    }

    /// <summary>When a calling app starts using the microphone, offers once to record the call.</summary>
    private void OfferToRecordCall()
    {
        if (!OfferCalls || _meeting is not null || _meetingStarting || !SpeechReady)
        {
            return;
        }

        var call = CallWatch.Active();
        if (call is null)
        {
            _offeredCall = null;
            return;
        }

        if (call != _offeredCall)
        {
            _offeredCall = call;
            _notifier.Show(call + " is using your microphone", [new ToastAction { Title = "Record meeting", Id = MeetingToast }]);
        }
    }

    /// <summary>The "meeting" command: starts recording a meeting, or stops and keeps it.</summary>
    private void ToggleMeeting()
    {
        if (_meetingStarting)
        {
            return;
        }

        if (_meeting is not null)
        {
            _ = FinishMeetingAsync();
            return;
        }

        if (!SpeechReady)
        {
            ShowSettingsOnVoice();
            return;
        }

        var fromPanel = _panel.IsOpen;
        HidePanels();
        _ = StartMeetingAsync(fromPanel);
    }

    /// <summary>The "meeting" command while a meeting is recorded: shows the live transcript in the panel.</summary>
    private void ShowLiveMeeting()
    {
        if (_meeting is not null && _meetingLive is { } live)
        {
            ShowPage(live.Page(_meetingTitle));
        }
    }

    private void EndLiveMeeting()
    {
        if (_meetingLive is not { } live)
        {
            return;
        }

        live.Close();
        _panel.EndPage(live.Body);
    }

    private async Task StartMeetingAsync(bool fromPanel)
    {
        _meetingStarting = true;
        try
        {
            var model = SpeechModel ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
            var path = SpeechModels.PathOf(model.Id) ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
            var speaker = SpeakerModel;
            var speakerPath = speaker is null ? null : SpeechModels.PathOf(speaker.Id);
            var started = NowMillis();
            _meetingTitle = await MeetingTitleAsync(started);
            _meetingId = SavedLibrary.NewId();
            var language = Synced.SpeechLanguage;
            var session = new MeetingSession(
                Engine,
                model.Id,
                path,
                language == SyncedSettings.AutoLanguage ? null : language,
                Synced.Vocabulary,
                MeetingAudioPath(_meetingId));
            try
            {
                // Reaching the devices and loading the speaker model take seconds, so the window must not wait for them.
                await Task.Run(() => session.Start(speakerPath is null ? null : speaker!.Id, speakerPath));
            }
            catch
            {
                session.Dispose();
                throw;
            }

            _meeting = session;
            _meetingStartedAt = started;
            var live = _meetingLive ??= new MeetingLiveView(ToggleMeeting);
            session.Heard += segments => _queue.TryEnqueue(() => live.Add(segments));
            live.Open(started);
            _tray.SetRecording(true);
            if (fromPanel)
            {
                ShowLiveMeeting();
            }
            else
            {
                ShowHud("Recording “" + ShortTitle(_meetingTitle) + "”", undo: false);
            }

            Changed?.Invoke();
        }
        catch (SpeechException ex)
        {
            Log.Write("Meeting", ex);
            ShowHud(ex.Message, undo: false);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DllNotFoundException or BadImageFormatException or InvalidOperationException)
        {
            Log.Write("Meeting", ex);
            ShowHud("Yank couldn’t start the meeting.", undo: false);
        }
        finally
        {
            _meetingStarting = false;
        }
    }

    private async Task FinishMeetingAsync()
    {
        if (_meeting is not { } session)
        {
            return;
        }

        _meeting = null;
        _finishingMeeting = session;
        _tray.SetRecording(false);
        EndLiveMeeting();
        _hud.ShowStatus("Writing up the meeting…");
        var id = _meetingId;
        var title = _meetingTitle;
        var startedAt = _meetingStartedAt;
        try
        {
            var result = await session.StopAsync();
            if (Quitting)
            {
                // The app is quitting and has already kept this meeting.
                return;
            }

            var endedAt = NowMillis();
            if (result.Segments.Count == 0)
            {
                DeleteMeetingAudio(id);
                ShowHud("Nothing was said in the meeting.", undo: false);
                return;
            }

            var record = SavedItems.SaveMeeting(id, title, startedAt, endedAt, SpeakersOf(result.Segments), TranscriptJson(result.Segments));
            ArmUndo("Saved the meeting", UndoScope.Snippet, () =>
            {
                SavedItems.Delete(record.Id);
                AfterLocalChange();
            });
            AfterLocalChange();
            _ = AttachMeetingAudioAsync(record.Id);
            if (ChosenAgent is not null)
            {
                _ = WriteMeetingNotesQuietlyAsync(record.Id);
            }
        }
        catch (Exception ex) when (ex is SpeechException or IOException or InvalidOperationException)
        {
            Log.Write("Meeting", ex);
            ShowHud("Yank couldn’t finish writing up the meeting.", undo: false);
        }
        finally
        {
            if (ReferenceEquals(_finishingMeeting, session))
            {
                _finishingMeeting = null;
            }

            session.Dispose();
            Changed?.Invoke();
        }
    }

    /// <summary>The speakers a transcript names, each by its number and its name: "You", "Them", or "Speaker 1" and so on.</summary>
    private static SavedSpeaker[] SpeakersOf(IReadOnlyList<SpokenSegment> segments) =>
        segments.Where(static segment => segment.Speaker is not null).Select(static segment => segment.Speaker!.Value).Distinct().Order()
            .Select(static number => new SavedSpeaker(SpeakerPrefix + number.ToString(CultureInfo.InvariantCulture), MeetingSession.SpeakerName(number))).ToArray();

    /// <summary>
    /// Keeps the meeting that is running, or is being written up, when the app quits, with what was written down so far, or marked "Not transcribed" when nothing
    /// was. The audio file is finished, so the recording is never lost.
    /// </summary>
    private void KeepMeetingForQuit()
    {
        if ((_meeting ?? _finishingMeeting) is not { } session)
        {
            return;
        }

        _meeting = null;
        _finishingMeeting = null;
        _meetingLive?.Close();
        try
        {
            var result = session.StopForQuit();
            var transcript = result.Segments.Count == 0 ? "" : TranscriptJson(result.Segments);
            var record = SavedItems.SaveMeeting(_meetingId, _meetingTitle, _meetingStartedAt, NowMillis(), SpeakersOf(result.Segments), transcript);
            if (result.Segments.Count == 0)
            {
                SavedItems.SetMeetingNotes(record.Id, NotTranscribed, [], []);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException or ObjectDisposedException)
        {
            Log.Write("Meeting", ex);
        }
        finally
        {
            session.Dispose();
        }
    }

    /// <summary>The name of the calendar event on now or about to start, or a name made from the time.</summary>
    private static async Task<string> MeetingTitleAsync(long nowMs)
    {
        var events = await Calendars.AroundAsync(TimeSpan.FromMinutes(CalendarLeadMinutes), TimeSpan.FromMinutes(CalendarLookAheadMinutes));
        if (events.Count > 0)
        {
            return events[0].Title;
        }

        return "Meeting " + DateTimeOffset.FromUnixTimeMilliseconds(nowMs).LocalDateTime.ToString("d MMM, HH:mm", CultureInfo.CurrentCulture);
    }

    private static string TranscriptJson(IReadOnlyList<SpokenSegment> segments)
    {
        var rows = new JsonArray();
        foreach (var segment in segments)
        {
            rows.Add(new JsonObject
            {
                ["speaker"] = segment.Speaker is { } speaker ? SpeakerPrefix + speaker.ToString(CultureInfo.InvariantCulture) : "",
                ["start"] = segment.StartMs,
                ["end"] = segment.EndMs,
                ["text"] = segment.Text,
            });
        }

        return new JsonObject { ["segments"] = rows }.ToJsonString();
    }

    private string MeetingAudioPath(string id) => Path.Combine(Database.SpeechDirectory, MeetingsFolder, id + AudioExtension);

    private void DeleteMeetingAudio(string id)
    {
        var path = MeetingAudioPath(id);
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("Meeting", ex);
        }
    }

    /// <summary>Removes the audio of meetings that are gone, at start, once the chance to undo a delete has passed.</summary>
    private void CleanMeetingAudio()
    {
        var folder = Path.Combine(Database.SpeechDirectory, MeetingsFolder);
        if (!Directory.Exists(folder))
        {
            return;
        }

        var meetings = SavedItems.All().Where(static record => record.Kind == SavedRecord.KindMeeting).ToDictionary(static record => record.Id, StringComparer.Ordinal);
        var unencoded = new List<string>();
        foreach (var file in Directory.EnumerateFiles(folder, "*" + AudioExtension))
        {
            var id = Path.GetFileNameWithoutExtension(file);
            if (!meetings.TryGetValue(id, out var meeting) || meeting.HasAudio)
            {
                DeleteMeetingAudio(id);
            }
            else if (!meeting.IsDeleted)
            {
                unencoded.Add(id);
            }
        }

        if (unencoded.Count > 0)
        {
            _ = AttachMeetingAudioAsync(unencoded);
        }
    }

    private Task AttachMeetingAudioAsync(string id) => AttachMeetingAudioAsync([id]);

    /// <summary>
    /// Encodes the recording of each meeting as AAC in MP4, keeps it as the meeting's content file so it syncs, and deletes the WAV once the meeting is written.
    /// A WAV that cannot be encoded stays and is tried again at the next start.
    /// </summary>
    private async Task AttachMeetingAudioAsync(IReadOnlyList<string> ids)
    {
        foreach (var id in ids)
        {
            var wav = MeetingAudioPath(id);
            var encoded = Path.ChangeExtension(wav, EncodedAudioExtension);
            try
            {
                if (!File.Exists(wav))
                {
                    continue;
                }

                await EncodeAacAsync(wav, encoded).ConfigureAwait(true);
                if (Quitting)
                {
                    return;
                }

                if (SavedItems.SetMeetingAudio(id, encoded) is not null)
                {
                    AfterLocalChange();
                    DeleteMeetingAudio(id);
                }
            }
            catch (Exception ex)
            {
                Log.Write("Meeting audio", ex);
                ShowHud("Yank couldn’t keep the meeting recording.", undo: false);
            }
            finally
            {
                try
                {
                    File.Delete(encoded);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                {
                    Log.Write("Meeting audio", ex);
                }
            }
        }
    }

    private static async Task EncodeAacAsync(string sourcePath, string targetPath)
    {
        var source = await StorageFile.GetFileFromPathAsync(sourcePath);
        var folder = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(targetPath)!);
        var target = await folder.CreateFileAsync(Path.GetFileName(targetPath), CreationCollisionOption.ReplaceExisting);
        var prepared = await new MediaTranscoder().PrepareFileTranscodeAsync(source, target, MediaEncodingProfile.CreateM4a(AudioEncodingQuality.Medium));
        if (!prepared.CanTranscode)
        {
            throw new InvalidOperationException("Windows cannot encode the meeting recording: " + prepared.FailureReason);
        }

        await prepared.TranscodeAsync();
    }

    /// <summary>A meeting's transcript as lines to read: the time, the speaker's name when there is one, and what was said.</summary>
    private async Task<IReadOnlyList<string>> TranscriptLinesAsync(SavedRecord record)
    {
        if (!record.HasTranscript)
        {
            return [];
        }

        var json = await ReadSavedTextAsync(record, SavedRecord.FileTranscript).ConfigureAwait(true);
        try
        {
            return TranscriptLines(json, record.Speakers);
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or FormatException)
        {
            Log.Write("Transcript", ex);
            return [];
        }
    }

    private static IReadOnlyList<string> TranscriptLines(string json, IReadOnlyList<SavedSpeaker> speakers)
    {
        if (JsonNode.Parse(json)?["segments"] is not JsonArray segments)
        {
            return [];
        }

        var names = speakers.ToDictionary(static speaker => speaker.Id, static speaker => speaker.Name, StringComparer.Ordinal);
        var lines = new List<string>(segments.Count);
        foreach (var segment in segments)
        {
            if (segment?["text"]?.GetValue<string>() is not { Length: > 0 } text)
            {
                continue;
            }

            var id = segment["speaker"]?.GetValue<string>() ?? "";
            var start = TimeSpan.FromMilliseconds(segment["start"]?.GetValue<long>() ?? 0);
            var who = id.Length == 0 ? "" : (names.TryGetValue(id, out var name) ? name : id) + ": ";
            lines.Add("[" + ClockOf(start) + "] " + who + text);
        }

        return lines;
    }

    internal static string ClockOf(TimeSpan time) =>
        time.TotalHours >= 1
            ? time.ToString(@"h\:mm\:ss", CultureInfo.InvariantCulture)
            : time.ToString(@"m\:ss", CultureInfo.InvariantCulture);

    /// <summary>
    /// Asks the agent for the notes of a meeting's transcript, as the Mac does, and keeps its summary, decisions and to-dos on the meeting.
    /// A long transcript is condensed part by part first.
    /// </summary>
    private void WriteMeetingNotes(string id, string title, string transcript, long meetingMs, AgentTool? choice = null) =>
        StartAgent("Summarise “" + ShortTitle(title) + "”", async (tool, command, token) =>
        {
            var notes = await AskMeetingNotesAsync(tool, command, title, transcript, meetingMs, token).ConfigureAwait(false);
            _queue.TryEnqueue(() => KeepMeetingNotes(id, notes));
            return notes.Summary;
        }, choice);

    /// <summary>Writes the notes of a meeting that has just ended without opening the panel, and says so quietly when they are ready.</summary>
    private async Task WriteMeetingNotesQuietlyAsync(string id)
    {
        try
        {
            if (ChosenAgent is not { } tool || SavedItems.Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindMeeting } record)
            {
                return;
            }

            var transcript = string.Join("\n\n", await TranscriptLinesAsync(record).ConfigureAwait(true));
            if (transcript.Trim().Length == 0)
            {
                return;
            }

            var meetingMs = record.StartedAt ?? record.CreatedAt;
            var command = await Task.Run(() => AgentLocator.Find(Database, tool)).ConfigureAwait(true);
            if (command is null)
            {
                ShowHud(tool.Title + " was not found on this PC.", undo: false);
                return;
            }

            var notes = await Task.Run(() => AskMeetingNotesAsync(tool, command, record.DisplayName, transcript, meetingMs, CancellationToken.None)).ConfigureAwait(true);
            if (Quitting)
            {
                return;
            }

            KeepMeetingNotes(id, notes);
            ShowHud("Notes for “" + ShortTitle(record.DisplayName) + "” are ready.", undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("Meeting notes", ex);
            ShowHud("Yank could not write the meeting notes.", undo: false);
        }
    }

    private async Task<WrittenNotes> AskMeetingNotesAsync(AgentTool tool, AgentCommand command, string title, string transcript, long meetingMs, CancellationToken token)
    {
        var chunks = Chunks(transcript);
        var material = transcript;
        if (chunks.Count > 1)
        {
            var parts = new List<string>(chunks.Count);
            foreach (var chunk in chunks)
            {
                var answer = await AgentProvider.AskAsync(tool, command, SummaryRequest(title, chunk, whole: false), token).ConfigureAwait(false);
                parts.Add(AgentCard.Parse(answer).PlainText);
            }

            material = string.Join("\n\n", parts);
        }

        var reply = await AgentProvider.AskAsync(tool, command, NotesReply.Instructions(meetingMs) + "\nTitle: " + title + "\n" + Fenced(material), token).ConfigureAwait(false);
        return NotesReply.Parse(AgentCard.Parse(reply).PlainText, meetingMs);
    }

    private void KeepMeetingNotes(string id, WrittenNotes notes)
    {
        if (SavedItems.Find(id) is not { IsDeleted: false, Kind: SavedRecord.KindMeeting } record)
        {
            return;
        }

        SavedItems.SetMeetingNotes(id, notes.Summary, notes.Decisions, NotesReply.CarryOver(notes.Todos, record.Todos));
        AfterLocalChange();
    }
}
