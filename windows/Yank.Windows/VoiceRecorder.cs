// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using System.Runtime.InteropServices;
using Windows.Media.Capture;
using Windows.Media.MediaProperties;
using Windows.Storage;

namespace Yank.Windows;

internal sealed record VoiceRecording(string FilePath, long DurationMs, FileStream? Pcm);

internal sealed class VoiceRecorder : IDisposable
{
    public const int MaxMinutes = 30;

    private const string PcmSuffix = ".pcm";
    private const float PcmShortScale = 32767f;

    private readonly MediaCapture _capture = new();
    private readonly AudioCapture _levels = new(loopback: false);
    private readonly object _gate = new();
    private readonly Stopwatch _clock = new();
    private FileStream? _pcm;
    private Timer? _limit;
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
            _pcm = new FileStream(FilePath + PcmSuffix, new FileStreamOptions
            {
                Mode = FileMode.CreateNew,
                Access = FileAccess.ReadWrite,
                Share = FileShare.None,
                BufferSize = 0,
                Options = FileOptions.DeleteOnClose,
            });
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("VoiceMemo", ex);
        }

        try
        {
            await Task.Run(_levels.Start);
        }
        catch (Exception ex) when (ex is SpeechException or AggregateException { InnerException: SpeechException })
        {
            Log.Write("VoiceMemo", ex);
            TakePcm()?.Dispose();
        }

        await _capture.StartRecordToStorageFileAsync(MediaEncodingProfile.CreateM4a(AudioEncodingQuality.Medium), file);
        _clock.Start();
        _limit = new Timer(_ => Full?.Invoke(), null, TimeSpan.FromMinutes(MaxMinutes), Timeout.InfiniteTimeSpan);
    }

    public async Task<VoiceRecording> StopAsync()
    {
        _clock.Stop();
        _limit?.Dispose();
        _levels.Stop();
        await _capture.StopRecordAsync();

        var pcm = TakePcm();
        return new VoiceRecording(FilePath, _clock.ElapsedMilliseconds, pcm);
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _limit?.Dispose();
        _levels.Dispose();
        TakePcm()?.Dispose();
        _capture.Dispose();
    }

    private FileStream? TakePcm()
    {
        lock (_gate)
        {
            var pcm = _pcm;
            _pcm = null;
            return pcm;
        }
    }

    private void OnSamples(float[] samples)
    {
        Heard?.Invoke(samples);
        lock (_gate)
        {
            if (_pcm is not { } file)
            {
                return;
            }

            var pcm = new short[samples.Length];
            for (var index = 0; index < samples.Length; index++)
            {
                pcm[index] = (short)Math.Clamp(samples[index] * PcmShortScale, short.MinValue, short.MaxValue);
            }

            try
            {
                file.Write(MemoryMarshal.AsBytes(pcm.AsSpan()));
            }
            catch (IOException ex)
            {
                Log.Write("VoiceMemo", ex);
                _pcm = null;
                file.Dispose();
            }
        }
    }
}
