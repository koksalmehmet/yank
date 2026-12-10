// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;

namespace Yank.Windows;

internal sealed partial class Host
{
    private const string VoiceFolder = "voice";
    private const string VoiceExtension = ".m4a";
    private const string VoiceMime = "audio/mp4";
    private const string VoiceNamePrefix = "Voice memo ";
    private const string VoiceNameFormat = "d MMM, HH:mm";
    private const string VoiceStopHint = "Run Record voice memo again to save it";
    private const long MinVoiceMemoMilliseconds = 1000;
    private const int VoiceLeftoverDays = 1;

    private VoiceRecorder? _voiceRecorder;
    private bool _voiceStarting;

    private void ToggleVoiceMemo()
    {
        if (_voiceStarting)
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
        ClearVoiceLeftovers();
        var recorder = new VoiceRecorder(Path.Combine(Database.SpeechDirectory, VoiceFolder, Guid.NewGuid().ToString("N") + VoiceExtension));
        recorder.Heard += samples =>
        {
            var level = Math.Min(1f, VoiceLevel(samples) * VoiceLevelGain);
            _queue.TryEnqueue(() => _hud.PushLevel(level));
        };
        recorder.Full += () => _queue.TryEnqueue(() => _ = FinishVoiceMemoAsync());
        recorder.Failed += message => _queue.TryEnqueue(() =>
        {
            Log.Write("VoiceMemo", new InvalidOperationException(message));
            _ = FinishVoiceMemoAsync();
        });
        try
        {
            await recorder.StartAsync();
        }
        catch (Exception ex)
        {
            Log.Write("VoiceMemo", ex);
            recorder.Dispose();
            DeleteVoiceFile(recorder.FilePath);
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

    private async Task FinishVoiceMemoAsync()
    {
        if (_voiceRecorder is not { } recorder)
        {
            return;
        }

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
            recorder.Dispose();
            Changed?.Invoke();
        }

        try
        {
            if (recording.DurationMs < MinVoiceMemoMilliseconds)
            {
                ShowHud("Nothing was recorded.", undo: false);
                return;
            }

            var name = VoiceNamePrefix + DateTimeOffset.FromUnixTimeMilliseconds(NowMillis() - recording.DurationMs).LocalDateTime.ToString(VoiceNameFormat, CultureInfo.CurrentCulture);
            var record = SavedItems.SaveVoice(name, recording.DurationMs, VoiceMime, recording.FilePath, null);
            ArmUndo("Saved the voice memo", UndoScope.Snippet, () =>
            {
                SavedItems.Delete(record.Id);
                AfterLocalChange();
            });
            AfterLocalChange();
            _ = TranscribeVoiceMemoAsync(record.Id, recording.Pcm);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("VoiceMemo", ex);
            ShowHud("Yank couldn’t keep the voice memo.", undo: false);
        }
        finally
        {
            DeleteVoiceFile(recording.FilePath);
        }
    }

    private async Task TranscribeVoiceMemoAsync(string id, short[]? pcm)
    {
        if (!SpeechAvailable || SavedItems.Files.Find(id, SavedRecord.FileContent) is not { } content)
        {
            return;
        }

        try
        {
            var text = await TranscribeMemoAsync(content.Path, pcm);
            if (!string.IsNullOrWhiteSpace(text) && SavedItems.SetVoiceTranscript(id, text) is not null)
            {
                AfterLocalChange();
            }
        }
        catch (SpeechException ex)
        {
            Log.Write("VoiceMemo", ex);
            ShowHud(ex.Message, undo: false);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("VoiceMemo", ex);
        }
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
