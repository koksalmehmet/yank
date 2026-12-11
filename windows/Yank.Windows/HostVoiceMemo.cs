// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.Data.Sqlite;

namespace Yank.Windows;

internal sealed partial class Host
{
    private const string VoiceFolder = "voice";
    private const string VoiceExtension = ".m4a";
    private const string VoiceMime = "audio/mp4";
    private const string VoiceNamePrefix = "Voice memo ";
    private const string VoiceNameFormat = "d MMM, HH:mm";
    private const string VoiceStopHint = "Run Record voice memo again to save it";
    private const string StopVoiceMemoFirst = "Stop the voice memo first.";
    private const long MinVoiceMemoMilliseconds = 1000;
    private const int VoiceLeftoverDays = 1;

    private VoiceRecorder? _voiceRecorder;
    private bool _voiceStarting;
    private bool _voiceStopping;
    private bool _voiceUploadLimitShown;

    private bool VoiceMemoRecording => _voiceStarting || _voiceStopping || _voiceRecorder is not null;

    private void ToggleVoiceMemo()
    {
        if (_voiceStarting || _voiceStopping)
        {
            return;
        }

        if (_voiceRecorder is not null)
        {
            _ = FinishVoiceMemoAsync();
            return;
        }

        if (_dictating || _dictationStarting || _meeting is not null || _meetingStarting)
        {
            ShowHud("Stop the other recording first.", undo: false);
            return;
        }

        HidePanels();
        _ = StartVoiceMemoAsync();
    }

    private async Task StartVoiceMemoAsync()
    {
        _voiceStarting = true;
        VoiceRecorder? recorder = null;
        try
        {
            ClearVoiceLeftovers();
            var starting = new VoiceRecorder(Path.Combine(Database.SpeechDirectory, VoiceFolder, Guid.NewGuid().ToString("N") + VoiceExtension));
            recorder = starting;
            starting.Heard += samples =>
            {
                var level = Math.Min(1f, VoiceLevel(samples) * VoiceLevelGain);
                _queue.TryEnqueue(() => _hud.PushLevel(level));
            };
            starting.Full += () => _queue.TryEnqueue(() => FinishCurrentVoiceMemo(starting));
            starting.Failed += message => _queue.TryEnqueue(() =>
            {
                Log.Write("VoiceMemo", new InvalidOperationException(message));
                FinishCurrentVoiceMemo(starting);
            });
            await starting.StartAsync();
        }
        catch (Exception ex)
        {
            Log.Write("VoiceMemo", ex);
            if (recorder is not null)
            {
                recorder.Dispose();
                DeleteVoiceFile(recorder.FilePath);
            }

            ShowHud(ex is UnauthorizedAccessException ? "Allow desktop apps to use the microphone in Windows settings." : "Yank couldn’t reach the microphone.", undo: false);
            return;
        }
        finally
        {
            _voiceStarting = false;
        }

        _voiceRecorder = recorder;
        _tray.SetRecording(true);
        _hud.ShowListening(VoiceStopHint);
        Changed?.Invoke();
    }

    private void FinishCurrentVoiceMemo(VoiceRecorder recorder)
    {
        if (ReferenceEquals(recorder, _voiceRecorder))
        {
            _ = FinishVoiceMemoAsync();
        }
    }

    private async Task FinishVoiceMemoAsync()
    {
        if (_voiceRecorder is not { } recorder)
        {
            return;
        }

        _voiceStopping = true;
        _voiceRecorder = null;
        _tray.SetRecording(false);
        _hud.ShowStatus("Saving the voice memo…");
        VoiceRecording recording;
        try
        {
            recording = await recorder.StopAsync();
        }
        catch (Exception ex)
        {
            Log.Write("VoiceMemo", ex);
            DeleteVoiceFile(recorder.FilePath);
            ShowHud("Yank couldn’t finish the voice memo.", undo: false);
            return;
        }
        finally
        {
            _voiceStopping = false;
            recorder.Dispose();
            Changed?.Invoke();
        }

        using var pcm = recording.Pcm;
        SavedRecord record;
        try
        {
            if (recording.DurationMs < MinVoiceMemoMilliseconds)
            {
                ShowHud("Nothing was recorded.", undo: false);
                return;
            }

            var name = VoiceNamePrefix + DateTimeOffset.FromUnixTimeMilliseconds(NowMillis() - recording.DurationMs).LocalDateTime.ToString(VoiceNameFormat, CultureInfo.CurrentCulture);
            record = SavedItems.SaveVoice(name, recording.DurationMs, VoiceMime, recording.FilePath, null);
            ArmUndo("Saved the voice memo", UndoScope.Snippet, () =>
            {
                SavedItems.Delete(record.Id);
                AfterLocalChange();
            });
            AfterLocalChange();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SqliteException)
        {
            Log.Write("VoiceMemo", ex);
            ShowHud("Yank couldn’t keep the voice memo.", undo: false);
            return;
        }
        finally
        {
            DeleteVoiceFile(recording.FilePath);
        }

        await TranscribeVoiceMemoAsync(record.Id, pcm);
    }

    private async Task TranscribeVoiceMemoAsync(string id, FileStream? pcm)
    {
        try
        {
            if (!SpeechAvailable || SavedItems.Files.Find(id, SavedRecord.FileContent) is not { } content)
            {
                return;
            }

            var text = await TranscribeMemoAsync(content.Path, pcm);
            if (!Quitting && !string.IsNullOrWhiteSpace(text) && SavedItems.SetVoiceTranscript(id, text) is not null)
            {
                AfterLocalChange();
            }
        }
        catch (SpeechException ex)
        {
            Log.Write("VoiceMemo", ex);
            ShowHud(ex.Message, undo: false);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SqliteException)
        {
            Log.Write("VoiceMemo", ex);
        }
    }

    private void ReportVoiceMemoSyncIssues(IReadOnlyList<string> issues)
    {
        var limited = issues.Any(static issue => issue.EndsWith(SyncEngine.VoiceMemoUploadTooLarge, StringComparison.Ordinal));
        if (limited && !_voiceUploadLimitShown)
        {
            ShowHud(SyncEngine.VoiceMemoUploadTooLarge, undo: false);
        }

        _voiceUploadLimitShown = limited;
    }

    private void EndVoiceMemo()
    {
        _voiceRecorder?.Dispose();
        _voiceRecorder = null;
    }

    private void ClearVoiceLeftovers()
    {
        var folder = Path.Combine(Database.SpeechDirectory, VoiceFolder);
        if (!Directory.Exists(folder))
        {
            return;
        }

        var cutoff = DateTime.UtcNow.AddDays(-VoiceLeftoverDays);
        foreach (var file in Directory.EnumerateFiles(folder, "*" + VoiceExtension).Where(candidate => File.GetLastWriteTimeUtc(candidate) < cutoff))
        {
            DeleteVoiceFile(file);
        }
    }

    private static void DeleteVoiceFile(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("VoiceMemo", ex);
        }
    }
}
