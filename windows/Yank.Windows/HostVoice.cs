// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Windows.Media.Core;
using Windows.Media.Playback;

namespace Yank.Windows;

internal sealed partial class Host
{
    private const string RecordingName = "recording";
    private const string DefaultAudioExtension = ".m4a";

    private static readonly Dictionary<string, string> AudioExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ["audio/mp4"] = ".m4a",
        ["audio/x-m4a"] = ".m4a",
        ["audio/aac"] = ".aac",
        ["audio/mpeg"] = ".mp3",
        ["audio/webm"] = ".webm",
        ["audio/ogg"] = ".ogg",
        ["audio/wav"] = ".wav",
        ["audio/x-wav"] = ".wav",
        ["audio/flac"] = ".flac",
    };

    private MediaPlayer? _voicePlayer;
    private MediaSource? _voiceSource;
    private string _voicePlayingId = "";

    private bool IsPlayingVoice(string id) => _voicePlayingId == id;

    private void ToggleVoice(SavedRecord record)
    {
        if (IsPlayingVoice(record.Id))
        {
            StopVoice();
            return;
        }

        _ = PlayVoiceAsync(record);
    }

    private async Task PlayVoiceAsync(SavedRecord record)
    {
        try
        {
            StopVoice();
            if (SavedItems.Files.Find(record.Id, SavedRecord.FileContent) is null)
            {
                ShowHud("Getting the recording…", undo: false);
            }

            var content = await SavedContentAsync(record, SavedRecord.FileContent).ConfigureAwait(true);
            if (content is null)
            {
                ShowHud("This recording is not on this PC yet.", undo: false);
                return;
            }

            var folder = Path.Combine(Paths.OpenedDirectory, record.Id);
            Directory.CreateDirectory(folder);
            var copy = Path.Combine(folder, RecordingName + AudioExtensionOf(record.Mime));
            if (!File.Exists(copy) || new FileInfo(copy).Length != content.Length)
            {
                File.Copy(content.Path, copy, overwrite: true);
            }

            var source = MediaSource.CreateFromUri(new Uri(copy));
            var player = new MediaPlayer { Source = source };
            player.MediaEnded += (_, _) => _queue.TryEnqueue(StopVoice);
            player.MediaFailed += (_, _) => _queue.TryEnqueue(() =>
            {
                StopVoice();
                ShowHud("Windows cannot play this recording. It is in File Explorer.", undo: false);
                Reveal(copy);
            });
            _voiceSource = source;
            _voicePlayer = player;
            _voicePlayingId = record.Id;
            player.Play();
            ShowHud("Playing “" + ShortTitle(record.DisplayName) + "”", undo: false);
            Changed?.Invoke();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            Log.Write("Voice", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void StopVoice()
    {
        if (_voicePlayer is null)
        {
            return;
        }

        _voicePlayer.Dispose();
        _voiceSource?.Dispose();
        _voicePlayer = null;
        _voiceSource = null;
        _voicePlayingId = "";
        Changed?.Invoke();
    }

    private static string AudioExtensionOf(string? mime)
    {
        var type = mime?.Split(';', 2)[0].Trim() ?? "";
        return AudioExtensions.TryGetValue(type, out var extension) ? extension : DefaultAudioExtension;
    }
}
