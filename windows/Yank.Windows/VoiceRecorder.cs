// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using Windows.Media.Capture;
using Windows.Media.MediaProperties;
using Windows.Storage;

namespace Yank.Windows;

internal sealed record VoiceRecording(string FilePath, long DurationMs, short[]? Pcm);

internal sealed class VoiceRecorder : IDisposable
{
    public const int MaxMinutes = 30;

    private const int SecondsPerMinute = 60;
    private const float PcmShortScale = 32767f;

    private readonly MediaCapture _capture = new();
    private readonly AudioCapture _levels = new(loopback: false);
    private readonly List<short> _pcm = [];
    private readonly object _gate = new();
    private readonly Stopwatch _clock = new();
    private bool _levelsRunning;
    private bool _full;
    private bool _disposed;

    public VoiceRecorder(string path)
    {
        FilePath = path;
    }

    public string FilePath { get; }

    public event Action<float[]>? Heard;

    public event Action? Full;

    public event Action<string>? Failed;

    public async Task StartAsync()
    {
        var folder = Path.GetDirectoryName(FilePath)!;
        Directory.CreateDirectory(folder);
        await _capture.InitializeAsync(new MediaCaptureInitializationSettings { StreamingCaptureMode = StreamingCaptureMode.Audio });
        _capture.Failed += (sender, args) => Failed?.Invoke(args.Message);
        var storage = await StorageFolder.GetFolderFromPathAsync(folder);
        var file = await storage.CreateFileAsync(Path.GetFileName(FilePath), CreationCollisionOption.ReplaceExisting);
        _levels.Samples += OnSamples;
        try
        {
            await Task.Run(_levels.Start);
            _levelsRunning = true;
        }
        catch (SpeechException ex)
        {
            Log.Write("VoiceMemo", ex);
        }

        await _capture.StartRecordToStorageFileAsync(MediaEncodingProfile.CreateM4a(AudioEncodingQuality.Medium), file);
        _clock.Start();
    }

    public async Task<VoiceRecording> StopAsync()
    {
        _clock.Stop();
        _levels.Stop();
        await _capture.StopRecordAsync();
        short[]? pcm = null;
        lock (_gate)
        {
            if (_levelsRunning && _pcm.Count > 0)
            {
                pcm = _pcm.ToArray();
            }
        }

        return new VoiceRecording(FilePath, _clock.ElapsedMilliseconds, pcm);
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _levels.Dispose();
        _capture.Dispose();
    }

    private void OnSamples(float[] samples)
    {
        Heard?.Invoke(samples);
        var reached = false;
        lock (_gate)
        {
            foreach (var sample in samples)
            {
                _pcm.Add((short)Math.Clamp(sample * PcmShortScale, short.MinValue, short.MaxValue));
            }

            if (!_full && _pcm.Count >= MaxMinutes * SecondsPerMinute * SpeechEngine.SampleRate)
            {
                _full = true;
                reached = true;
            }
        }

        if (reached)
        {
            Full?.Invoke();
        }
    }
}
