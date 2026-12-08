// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Threading.Channels;

namespace Yank.Windows;

internal sealed record MeetingResult(IReadOnlyList<SpokenSegment> Segments, long DurationMs);

/// <summary>
/// One recorded meeting. It listens to the microphone and to what the speakers play, mixes them, writes the audio to a file on this
/// computer, and writes the speech down a stretch at a time, cutting at pauses. Nothing leaves the computer.
/// </summary>
internal sealed class MeetingSession : IDisposable
{
    private const int MixIntervalMilliseconds = 100;
    private const int MinChunkSeconds = 6;
    private const int MaxChunkSeconds = 25;
    private const int PauseMilliseconds = 700;
    private const int QuietSearchSeconds = 5;
    private const int QuietWindowMilliseconds = 200;
    private const float PauseLevel = 0.012f;
    private const float SilenceFloor = 0.003f;
    private const int WavHeaderBytes = 44;
    private const int WavBitsPerSample = 16;
    private const float WavScale = 32767f;
    private const int JoinMilliseconds = 3000;

    private readonly SpeechEngine _engine;
    private readonly string _modelId;
    private readonly string _modelPath;
    private readonly string? _language;
    private readonly IReadOnlyList<VocabularyTerm> _vocabulary;
    private readonly string _audioPath;
    private readonly object _gate = new();
    private readonly List<float> _mic = [];
    private readonly List<float> _speakers = [];
    private readonly List<float> _buffer = [];
    private readonly List<SpokenSegment> _heard = [];
    private readonly ManualResetEventSlim _stop = new(false);
    private readonly Channel<(float[] Pcm, long StartMs)> _work = Channel.CreateUnbounded<(float[] Pcm, long StartMs)>();
    private AudioCapture? _micCapture;
    private AudioCapture? _speakerCapture;
    private FileStream? _wav;
    private Thread? _mixer;
    private Task? _writer;
    private long _emittedSamples;
    private long _wavSamples;

    public MeetingSession(SpeechEngine engine, string modelId, string modelPath, string? language, IReadOnlyList<VocabularyTerm> vocabulary, string audioPath)
    {
        _engine = engine;
        _modelId = modelId;
        _modelPath = modelPath;
        _language = language;
        _vocabulary = vocabulary;
        _audioPath = audioPath;
    }

    /// <summary>New speech was written down. Raised on a worker thread, with only the stretches that are new.</summary>
    public event Action<IReadOnlyList<SpokenSegment>>? Heard;

    /// <summary>Starts listening. Throws when the microphone cannot be reached. A speaker model is optional, and so are the speakers.</summary>
    public void Start(string? speakerModelId, string? speakerModelPath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(_audioPath)!);
        _wav = new FileStream(_audioPath, FileMode.Create, FileAccess.Write, FileShare.Read);
        _wav.Write(new byte[WavHeaderBytes]);
        try
        {
            _engine.BeginMeeting(speakerModelId, speakerModelPath);
        }
        catch (SpeechException ex)
        {
            Log.Write("Meeting", ex);
        }

        _micCapture = new AudioCapture(loopback: false);
        _micCapture.Samples += samples => Add(_mic, samples);
        _micCapture.Start();
        try
        {
            var speakers = new AudioCapture(loopback: true);
            speakers.Samples += samples => Add(_speakers, samples);
            speakers.Start();
            _speakerCapture = speakers;
        }
        catch (SpeechException ex)
        {
            Log.Write("Meeting", ex);
        }

        _writer = Task.Run(WriteDownAsync);
        _mixer = new Thread(Mix) { IsBackground = true, Name = "Yank meeting" };
        _mixer.Start();
    }

    /// <summary>Stops listening, finishes writing down what was heard, and returns the whole transcript.</summary>
    public async Task<MeetingResult> StopAsync()
    {
        _micCapture?.Stop();
        _speakerCapture?.Stop();
        _stop.Set();
        _mixer?.Join(JoinMilliseconds);
        lock (_gate)
        {
            if (_buffer.Count >= SpeechEngine.MinimumSamples)
            {
                Emit(_buffer.Count);
            }

            _buffer.Clear();
        }

        _work.Writer.Complete();
        if (_writer is not null)
        {
            await _writer.ConfigureAwait(false);
        }

        FinishWav();
        var turns = _engine.EndMeeting();
        var segments = Relabel(_heard, turns);
        return new MeetingResult(segments, _wavSamples * 1000 / SpeechEngine.SampleRate);
    }

    /// <summary>Releases everything. The mixer and the writer are finished first, so quitting during a meeting never disposes what they still use.</summary>
    public void Dispose()
    {
        _micCapture?.Dispose();
        _speakerCapture?.Dispose();
        _stop.Set();
        _mixer?.Join(JoinMilliseconds);
        _work.Writer.TryComplete();
        try
        {
            _writer?.Wait(JoinMilliseconds);
        }
        catch (AggregateException ex)
        {
            Log.Write("Meeting", ex);
        }

        _wav?.Dispose();
        _stop.Dispose();
    }

    private void Add(List<float> target, float[] samples)
    {
        lock (_gate)
        {
            target.AddRange(samples);
        }
    }

    /// <summary>Runs on its own thread: every moment takes what the microphone heard, adds what the speakers played, and passes it on.</summary>
    private void Mix()
    {
        while (!_stop.Wait(MixIntervalMilliseconds))
        {
            MixOnce();
        }

        MixOnce();
    }

    private void MixOnce()
    {
        float[] mixed;
        lock (_gate)
        {
            mixed = _mic.ToArray();
            _mic.Clear();
            var take = Math.Min(mixed.Length, _speakers.Count);
            for (var index = 0; index < take; index++)
            {
                mixed[index] = Math.Clamp(mixed[index] + _speakers[index], -1f, 1f);
            }

            _speakers.RemoveRange(0, take);
        }

        if (mixed.Length == 0)
        {
            return;
        }

        WriteWav(mixed);
        lock (_gate)
        {
            _buffer.AddRange(mixed);
            var cut = CutPoint();
            if (cut > 0)
            {
                Emit(cut);
            }
        }
    }

    /// <summary>Where to end the next stretch: at a pause once there is enough, or at the quietest moment when it grows long. Zero means not yet.</summary>
    private int CutPoint()
    {
        var rate = SpeechEngine.SampleRate;
        if (_buffer.Count >= MaxChunkSeconds * rate)
        {
            var window = QuietWindowMilliseconds * rate / 1000;
            var searchStart = _buffer.Count - (QuietSearchSeconds * rate);
            var quietest = searchStart;
            var quietestLevel = float.MaxValue;
            for (var start = searchStart; start + window <= _buffer.Count; start += window / 2)
            {
                var level = Level(start, window);
                if (level < quietestLevel)
                {
                    quietestLevel = level;
                    quietest = start + (window / 2);
                }
            }

            return quietest;
        }

        var pause = PauseMilliseconds * rate / 1000;
        return _buffer.Count >= MinChunkSeconds * rate && Level(_buffer.Count - pause, pause) < PauseLevel ? _buffer.Count : 0;
    }

    private float Level(int start, int count)
    {
        double sum = 0;
        for (var index = start; index < start + count; index++)
        {
            sum += _buffer[index] * _buffer[index];
        }

        return (float)Math.Sqrt(sum / count);
    }

    /// <summary>Hands the first <paramref name="count"/> samples to the writer. A stretch that is only silence is skipped, but its time still counts.</summary>
    private void Emit(int count)
    {
        var chunk = _buffer.GetRange(0, count).ToArray();
        _buffer.RemoveRange(0, count);
        var startMs = _emittedSamples * 1000 / SpeechEngine.SampleRate;
        _emittedSamples += count;
        var loud = chunk.Any(static sample => Math.Abs(sample) > SilenceFloor);
        if (loud)
        {
            _work.Writer.TryWrite((chunk, startMs));
        }
    }

    private async Task WriteDownAsync()
    {
        await foreach (var (pcm, startMs) in _work.Reader.ReadAllAsync().ConfigureAwait(false))
        {
            try
            {
                var segments = _engine.TranscribeChunk(pcm, startMs, _modelId, _modelPath, _language, _vocabulary);
                lock (_gate)
                {
                    _heard.AddRange(segments);
                }

                if (segments.Count > 0)
                {
                    Heard?.Invoke(segments);
                }
            }
            catch (SpeechException ex)
            {
                Log.Write("Meeting", ex);
            }
        }
    }

    private void WriteWav(float[] samples)
    {
        var bytes = new byte[samples.Length * 2];
        for (var index = 0; index < samples.Length; index++)
        {
            var value = (short)Math.Clamp(samples[index] * WavScale, short.MinValue, short.MaxValue);
            bytes[index * 2] = (byte)(value & 0xFF);
            bytes[(index * 2) + 1] = (byte)((value >> 8) & 0xFF);
        }

        _wav?.Write(bytes);
        _wavSamples += samples.Length;
    }

    /// <summary>Fills in the audio file's header, which is written last because its sizes are not known before.</summary>
    private void FinishWav()
    {
        if (_wav is null)
        {
            return;
        }

        var dataBytes = (int)Math.Min(int.MaxValue - WavHeaderBytes, _wavSamples * 2);
        var header = new byte[WavHeaderBytes];
        using (var writer = new BinaryWriter(new MemoryStream(header)))
        {
            writer.Write("RIFF"u8);
            writer.Write(WavHeaderBytes - 8 + dataBytes);
            writer.Write("WAVE"u8);
            writer.Write("fmt "u8);
            writer.Write(16);
            writer.Write((short)1);
            writer.Write((short)1);
            writer.Write(SpeechEngine.SampleRate);
            writer.Write(SpeechEngine.SampleRate * 2);
            writer.Write((short)2);
            writer.Write((short)WavBitsPerSample);
            writer.Write("data"u8);
            writer.Write(dataBytes);
        }

        _wav.Seek(0, SeekOrigin.Begin);
        _wav.Write(header);
        _wav.Dispose();
        _wav = null;
    }

    /// <summary>The final speaker turns are more exact than the ones heard live, so each stretch takes the speaker whose turn overlaps it most.</summary>
    private static IReadOnlyList<SpokenSegment> Relabel(IReadOnlyList<SpokenSegment> segments, IReadOnlyList<SpokenSegment> turns)
    {
        if (turns.Count == 0)
        {
            return segments;
        }

        return segments.Select(segment =>
        {
            int? best = segment.Speaker;
            long bestOverlap = 0;
            foreach (var turn in turns)
            {
                var overlap = Math.Min(segment.EndMs, turn.EndMs) - Math.Max(segment.StartMs, turn.StartMs);
                if (overlap > bestOverlap)
                {
                    bestOverlap = overlap;
                    best = turn.Speaker;
                }
            }

            return segment with { Speaker = best };
        }).ToArray();
    }
}
