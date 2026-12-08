// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using System.Threading.Channels;

namespace Yank.Windows;

internal sealed record MeetingResult(IReadOnlyList<SpokenSegment> Segments, long DurationMs);

/// <summary>
/// One recorded meeting. It listens to the microphone and to what the speakers play, mixes them into the audio file on this computer,
/// and writes each one's speech down separately a stretch at a time, cutting at pauses: the microphone is "You" and what the speakers
/// play is "Them", or the people the speaker model tells apart in it. Nothing leaves the computer.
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
    private const int PadSlackMilliseconds = 200;
    private const int MaxSpeakerBacklogSeconds = 30;

    /// <summary>The speaker numbers a meeting is written with: the microphone, the sound the computer plays, then the people the speaker model told apart.</summary>
    public const int You = 1;
    public const int Them = 2;
    private const int RoomSpeakerOffset = 2;

    private readonly SpeechEngine _engine;
    private readonly string _modelId;
    private readonly string _modelPath;
    private readonly string? _language;
    private readonly IReadOnlyList<VocabularyTerm> _vocabulary;
    private readonly string _audioPath;
    private readonly object _gate = new();
    private readonly List<float> _mic = [];
    private readonly List<float> _speakers = [];
    private readonly Lane _micLane = new(microphone: true);
    private readonly Lane _speakerLane = new(microphone: false);
    private readonly List<(SpokenSegment Segment, bool Microphone)> _heard = [];
    private readonly ManualResetEventSlim _stop = new(false);
    private readonly CancellationTokenSource _abandon = new();
    private readonly Stopwatch _clock = new();
    private readonly Channel<(float[] Pcm, long StartMs, bool Microphone, bool Loud)> _work = Channel.CreateUnbounded<(float[] Pcm, long StartMs, bool Microphone, bool Loud)>();
    private AudioCapture? _micCapture;
    private AudioCapture? _speakerCapture;
    private FileStream? _wav;
    private Thread? _mixer;
    private Task? _writer;
    private long _wavSamples;
    private bool _disposed;

    /// <summary>What one source has heard and not yet handed on to be written down.</summary>
    private sealed class Lane(bool microphone)
    {
        public bool Microphone { get; } = microphone;

        public List<float> Buffer { get; } = [];

        /// <summary>How many samples have come in, silence added for the time nothing came.</summary>
        public long Received { get; set; }

        public long EmittedSamples { get; set; }
    }

    public MeetingSession(SpeechEngine engine, string modelId, string modelPath, string? language, IReadOnlyList<VocabularyTerm> vocabulary, string audioPath)
    {
        _engine = engine;
        _modelId = modelId;
        _modelPath = modelPath;
        _language = language;
        _vocabulary = vocabulary;
        _audioPath = audioPath;
    }

    /// <summary>The name a meeting's speaker number is shown and saved with.</summary>
    public static string SpeakerName(int number) => number switch
    {
        You => "You",
        Them => "Them",
        _ => "Speaker " + (number - RoomSpeakerOffset).ToString(System.Globalization.CultureInfo.InvariantCulture),
    };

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
        _micCapture.Samples += samples => Add(_mic, _micLane, samples);
        _micCapture.Start();
        try
        {
            var speakers = new AudioCapture(loopback: true);
            speakers.Samples += samples => Add(_speakers, _speakerLane, samples);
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
            foreach (var lane in new[] { _micLane, _speakerLane })
            {
                if (lane.Buffer.Count >= SpeechEngine.MinimumSamples)
                {
                    Emit(lane, lane.Buffer.Count);
                }

                lane.Buffer.Clear();
            }
        }

        _work.Writer.TryComplete();
        if (_writer is not null)
        {
            await _writer.ConfigureAwait(false);
        }

        FinishWav();
        var turns = _engine.EndMeeting();
        return new MeetingResult(Relabel(HeardSoFar(), turns), _wavSamples * 1000 / SpeechEngine.SampleRate);
    }

    /// <summary>
    /// Ends the meeting at once, when the app quits: the audio file is finished, and what has been written down so far is returned. The stretch
    /// being written down is not waited for, and the ones queued behind it are dropped. The audio keeps all of it.
    /// </summary>
    public MeetingResult StopForQuit()
    {
        _micCapture?.Stop();
        _speakerCapture?.Stop();
        _stop.Set();
        _mixer?.Join(JoinMilliseconds);
        _abandon.Cancel();
        _work.Writer.TryComplete();
        FinishWav();
        return new MeetingResult(HeardSoFar().Select(static item => item.Segment).OrderBy(static segment => segment.StartMs).ToArray(), _wavSamples * 1000 / SpeechEngine.SampleRate);
    }

    private IReadOnlyList<(SpokenSegment Segment, bool Microphone)> HeardSoFar()
    {
        lock (_gate)
        {
            return _heard.ToArray();
        }
    }

    /// <summary>Releases everything. The mixer and the writer are finished first, so quitting during a meeting never disposes what they still use.</summary>
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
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
        _abandon.Dispose();
    }

    private void Add(List<float> pending, Lane lane, float[] samples)
    {
        lock (_gate)
        {
            if (!_clock.IsRunning)
            {
                _clock.Start();
            }
            else if (lane.Microphone && lane.Received == 0)
            {
                // The speakers began first, so the microphone starts with silence for as long as the clock has run, and the two stay in step.
                var lead = new float[_clock.ElapsedMilliseconds * SpeechEngine.SampleRate / 1000];
                pending.AddRange(lead);
                lane.Buffer.AddRange(lead);
                lane.Received += lead.Length;
            }

            pending.AddRange(samples);
            lane.Buffer.AddRange(samples);
            lane.Received += samples.Length;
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
            PadSpeakers();
            mixed = _mic.ToArray();
            _mic.Clear();
            var take = Math.Min(mixed.Length, _speakers.Count);
            for (var index = 0; index < take; index++)
            {
                mixed[index] = Math.Clamp(mixed[index] + _speakers[index], -1f, 1f);
            }

            _speakers.RemoveRange(0, take);
            var backlog = _speakers.Count - (MaxSpeakerBacklogSeconds * SpeechEngine.SampleRate);
            if (backlog > 0)
            {
                _speakers.RemoveRange(0, backlog);
            }
        }

        if (mixed.Length > 0)
        {
            WriteWav(mixed);
        }

        lock (_gate)
        {
            foreach (var lane in new[] { _micLane, _speakerLane })
            {
                var cut = CutPoint(lane);
                if (cut > 0)
                {
                    Emit(lane, cut);
                }
            }
        }
    }

    /// <summary>
    /// The speakers deliver nothing while nothing plays. Silence is added for that time, so what they play later is written down at the
    /// time it was heard and lines up with the microphone.
    /// </summary>
    private void PadSpeakers()
    {
        var behind = (_clock.ElapsedMilliseconds * SpeechEngine.SampleRate / 1000) - _speakerLane.Received;
        if (behind <= PadSlackMilliseconds * SpeechEngine.SampleRate / 1000)
        {
            return;
        }

        var silence = new float[(int)behind];
        _speakers.AddRange(silence);
        _speakerLane.Buffer.AddRange(silence);
        _speakerLane.Received += behind;
    }

    /// <summary>Where to end the next stretch of a source: at a pause once there is enough, or at the quietest moment when it grows long. Zero means not yet.</summary>
    private static int CutPoint(Lane lane)
    {
        var rate = SpeechEngine.SampleRate;
        var buffer = lane.Buffer;
        if (buffer.Count >= MaxChunkSeconds * rate)
        {
            var window = QuietWindowMilliseconds * rate / 1000;
            var searchStart = buffer.Count - (QuietSearchSeconds * rate);
            var quietest = searchStart;
            var quietestLevel = float.MaxValue;
            for (var start = searchStart; start + window <= buffer.Count; start += window / 2)
            {
                var level = Level(buffer, start, window);
                if (level < quietestLevel)
                {
                    quietestLevel = level;
                    quietest = start + (window / 2);
                }
            }

            return quietest;
        }

        var pause = PauseMilliseconds * rate / 1000;
        return buffer.Count >= MinChunkSeconds * rate && Level(buffer, buffer.Count - pause, pause) < PauseLevel ? buffer.Count : 0;
    }

    private static float Level(List<float> buffer, int start, int count)
    {
        double sum = 0;
        for (var index = start; index < start + count; index++)
        {
            sum += buffer[index] * buffer[index];
        }

        return (float)Math.Sqrt(sum / count);
    }

    /// <summary>
    /// Hands the first <paramref name="count"/> samples of a source to the writer. A stretch that is only silence is not written down, but its
    /// time still counts, and the speakers' silence still goes to the speaker model so its turn times stay in step with the recording.
    /// </summary>
    private void Emit(Lane lane, int count)
    {
        var chunk = lane.Buffer.GetRange(0, count).ToArray();
        lane.Buffer.RemoveRange(0, count);
        var startMs = lane.EmittedSamples * 1000 / SpeechEngine.SampleRate;
        lane.EmittedSamples += count;
        var loud = chunk.Any(static sample => Math.Abs(sample) > SilenceFloor);
        if (loud || !lane.Microphone)
        {
            _work.Writer.TryWrite((chunk, startMs, lane.Microphone, loud));
        }
    }

    /// <summary>The number a stretch is written with: you for the microphone, else the person the speaker model heard in what the speakers played, or them.</summary>
    private static int SpeakerOf(SpokenSegment segment, bool microphone)
    {
        if (microphone)
        {
            return You;
        }

        return segment.Speaker is { } other ? other + RoomSpeakerOffset : Them;
    }

    private async Task WriteDownAsync()
    {
        try
        {
            await foreach (var (pcm, startMs, microphone, loud) in _work.Reader.ReadAllAsync(_abandon.Token).ConfigureAwait(false))
            {
                try
                {
                    if (!loud)
                    {
                        _engine.FollowSpeakers(pcm);
                        continue;
                    }

                    var segments = _engine.TranscribeChunk(pcm, startMs, _modelId, _modelPath, _language, _vocabulary, tellSpeakers: !microphone)
                        .Select(segment => segment with { Speaker = SpeakerOf(segment, microphone) })
                        .ToArray();
                    lock (_gate)
                    {
                        _heard.AddRange(segments.Select(segment => (segment, microphone)));
                    }

                    if (segments.Length > 0)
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
        catch (OperationCanceledException)
        {
            // The app is quitting: what was written down so far is kept, and the rest stays in the audio.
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
        lock (_gate)
        {
            WriteWavHeader();
        }
    }

    private void WriteWavHeader()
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

    /// <summary>
    /// The final speaker turns are more exact than the ones heard live, so each stretch of what the speakers played takes the person whose turn
    /// overlaps it most. The microphone stays "You". The result is in the order the words were said.
    /// </summary>
    private static IReadOnlyList<SpokenSegment> Relabel(IReadOnlyList<(SpokenSegment Segment, bool Microphone)> heard, IReadOnlyList<SpokenSegment> turns)
    {
        return heard.Select(item =>
        {
            if (item.Microphone || turns.Count == 0)
            {
                return item.Segment;
            }

            var best = item.Segment.Speaker;
            long bestOverlap = 0;
            foreach (var turn in turns)
            {
                var overlap = Math.Min(item.Segment.EndMs, turn.EndMs) - Math.Max(item.Segment.StartMs, turn.StartMs);
                if (overlap > bestOverlap && turn.Speaker is { } other)
                {
                    bestOverlap = overlap;
                    best = other + RoomSpeakerOffset;
                }
            }

            return item.Segment with { Speaker = best };
        }).OrderBy(static segment => segment.StartMs).ToArray();
    }
}
