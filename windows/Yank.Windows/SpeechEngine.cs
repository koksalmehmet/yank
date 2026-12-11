// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Yank.Core;

namespace Yank.Windows;

public sealed class SpeechException : Exception
{
    public SpeechException(string message)
        : base(message)
    {
    }

    public SpeechException(string message, Exception inner)
        : base(message, inner)
    {
    }
}

/// <summary>One stretch of speech, with the speaker (counted from 1) when a speaker model told them apart.</summary>
internal sealed record SpokenSegment(int? Speaker, long StartMs, long EndMs, string Text);

internal sealed record SpokenText(string Text, IReadOnlyList<SpokenSegment> Segments);

/// <summary>
/// Yank's one speech engine: transcribe.cpp, pinned at the commit in docs/transcribe-cpp. Audio is 16 kHz mono float32. Nothing here
/// touches the network. One model of each kind stays loaded between runs. Calls are serialised, because the engine runs one job at a time.
/// </summary>
internal sealed class SpeechEngine : IDisposable
{
    public const int SampleRate = 16_000;
    public const int MinimumSamples = SampleRate / 4;

    private static readonly object BackendGate = new();
    private static bool _backendsReady;

    private readonly object _gate = new();
    private readonly Func<string?> _detectorPath;
    private LoadedModel? _speech;
    private LoadedModel? _speakers;
    private LoadedModel? _detector;
    private IntPtr _meetingStream;
    private IReadOnlyList<SpokenSegment> _meetingTurns = [];

    /// <param name="detectorPath">Gives the speech detector's file, or null when it is not on this computer.</param>
    public SpeechEngine(Func<string?> detectorPath)
    {
        _detectorPath = detectorPath;
    }

    /// <summary>Whether the engine's library is here. Without it nothing else in this class works.</summary>
    public static bool IsPresent()
    {
        try
        {
            return TranscribeNative.transcribe_version() != IntPtr.Zero;
        }
        catch (DllNotFoundException)
        {
            return false;
        }
        catch (BadImageFormatException)
        {
            return false;
        }
    }

    /// <summary>Writes down what was said. <paramref name="language"/> is a code such as "en", or null to let the model decide.</summary>
    public SpokenText Transcribe(float[] pcm, string modelId, string modelPath, string? language, IReadOnlyList<VocabularyTerm> vocabulary)
    {
        if (pcm.Length < MinimumSamples)
        {
            throw new SpeechException("Nothing was said.");
        }

        lock (_gate)
        {
            var (speech, offsetMs) = TrimToSpeech(pcm);
            if (speech.Length < MinimumSamples)
            {
                return new SpokenText("", []);
            }

            var loaded = Load(ref _speech, modelId, modelPath, TranscribeNative.RoleAsr);
            using var options = new RunOptions(loaded, language, vocabulary);
            var parameters = options.Parameters;
            var status = TranscribeNative.transcribe_run(loaded.Session, speech, speech.Length, ref parameters);
            if (!TranscribeNative.KeepsResult(status))
            {
                throw new SpeechException(status switch
                {
                    TranscribeNative.StatusUnsupportedLanguage => "That model doesn’t understand that language.",
                    TranscribeNative.StatusInputTooLong => "That recording is too long for this model.",
                    _ => "Yank couldn’t write that down.",
                });
            }

            var spoken = ReadResult(loaded.Session);
            return offsetMs == 0
                ? spoken
                : spoken with { Segments = spoken.Segments.Select(segment => segment with { StartMs = segment.StartMs + offsetMs, EndMs = segment.EndMs + offsetMs }).ToArray() };
        }
    }

    /// <summary>Starts a meeting. With a speaker model that takes live audio, each chunk is followed by who spoke.</summary>
    public void BeginMeeting(string? speakerModelId, string? speakerModelPath)
    {
        lock (_gate)
        {
            EndStream();
            if (speakerModelId is null || speakerModelPath is null)
            {
                return;
            }

            var loaded = Load(ref _speakers, speakerModelId, speakerModelPath, TranscribeNative.RoleDiarize);
            var info = new TranscribeNative.DiarizeInfo();
            TranscribeNative.transcribe_diarize_info_init(ref info);
            RequireStructSize("diarize info", TranscribeNative.AbiDiarizeInfo, info.StructSize, Marshal.SizeOf<TranscribeNative.DiarizeInfo>());
            if (TranscribeNative.transcribe_diarize_get_info(loaded.Model, ref info) != TranscribeNative.StatusOk || info.SupportsStreaming == 0)
            {
                return;
            }

            if (TranscribeNative.transcribe_diarize_session_init(loaded.Model, IntPtr.Zero, out var stream) != TranscribeNative.StatusOk)
            {
                throw new SpeechException("Yank couldn’t start telling speakers apart.");
            }

            if (TranscribeNative.transcribe_diarize_stream_begin(stream, IntPtr.Zero) != TranscribeNative.StatusOk)
            {
                TranscribeNative.transcribe_diarize_session_free(stream);
                throw new SpeechException("Yank couldn’t start telling speakers apart.");
            }

            _meetingStream = stream;
        }
    }

    /// <summary>Gives the speaker model the next stretch of what the speakers played, without writing it down, so its turn times follow the recording.</summary>
    public void FollowSpeakers(float[] pcm)
    {
        lock (_gate)
        {
            if (_meetingStream == IntPtr.Zero)
            {
                return;
            }

            if (TranscribeNative.transcribe_diarize_stream_feed(_meetingStream, pcm, pcm.Length) != TranscribeNative.StatusOk)
            {
                throw new SpeechException("Yank couldn’t follow the speakers in the meeting.");
            }

            _meetingTurns = ReadTurns(_meetingStream);
        }
    }

    /// <summary>
    /// Writes down the next stretch of a meeting. <paramref name="startMs"/> is where the chunk begins in the recording. Only the
    /// stretches of one source are fed to the speaker model, so <paramref name="tellSpeakers"/> says whether this one is.
    /// </summary>
    public IReadOnlyList<SpokenSegment> TranscribeChunk(float[] pcm, long startMs, string modelId, string modelPath, string? language, IReadOnlyList<VocabularyTerm> vocabulary, bool tellSpeakers)
    {
        if (tellSpeakers)
        {
            FollowSpeakers(pcm);
        }

        if (pcm.Length < MinimumSamples)
        {
            return [];
        }

        var spoken = Transcribe(pcm, modelId, modelPath, language, vocabulary);
        var durationMs = (long)pcm.Length * 1000 / SampleRate;
        IReadOnlyList<SpokenSegment> pieces = spoken.Segments.Count == 0 && spoken.Text.Length > 0
            ? new[] { new SpokenSegment(null, 0, durationMs, spoken.Text) }
            : spoken.Segments;
        return pieces.Where(static piece => piece.Text.Length > 0).Select(piece =>
        {
            var start = startMs + piece.StartMs;
            var end = startMs + Math.Max(piece.EndMs, piece.StartMs);
            return new SpokenSegment(tellSpeakers ? SpeakerAt(start, end) : null, start, end, piece.Text);
        }).ToArray();
    }

    /// <summary>Ends the meeting and returns the final speaker turns, which are more exact than the ones heard live.</summary>
    public IReadOnlyList<SpokenSegment> EndMeeting()
    {
        lock (_gate)
        {
            try
            {
                if (_meetingStream == IntPtr.Zero)
                {
                    return [];
                }

                return TranscribeNative.transcribe_diarize_stream_flush(_meetingStream) == TranscribeNative.StatusOk ? ReadTurns(_meetingStream) : _meetingTurns;
            }
            finally
            {
                EndStream();
            }
        }
    }

    public void Unload()
    {
        lock (_gate)
        {
            EndStream();
            _speech?.Dispose();
            _speech = null;
            _speakers?.Dispose();
            _speakers = null;
            _detector?.Dispose();
            _detector = null;
        }
    }

    public void Dispose() => Unload();

    private static void RequireStructSize(string name, int which, ulong initialised, int managed)
    {
        if (initialised != (ulong)managed)
        {
            throw new InvalidOperationException($"The speech engine's {name} is {initialised} bytes, not the {managed} Yank expects.");
        }

        TranscribeNative.RequireSize(name, which, managed);
    }

    /// <summary>
    /// The audio from the first speech to the last, and how far into the recording it starts. Without the detector, or when it cannot run,
    /// the audio is kept whole. No speech at all gives no audio.
    /// </summary>
    private (float[] Speech, long OffsetMs) TrimToSpeech(float[] pcm)
    {
        if (_detectorPath() is not { } path)
        {
            return (pcm, 0);
        }

        try
        {
            var loaded = Load(ref _detector, path, path, TranscribeNative.RoleVad);
            if (TranscribeNative.transcribe_vad_session_init(loaded.Model, IntPtr.Zero, out var session) != TranscribeNative.StatusOk)
            {
                throw new SpeechException("Yank couldn’t start the speech detector.");
            }

            try
            {
                var parameters = new TranscribeNative.VadParams();
                TranscribeNative.transcribe_vad_params_init(ref parameters);
                RequireStructSize("detector parameters", TranscribeNative.AbiVadParams, parameters.StructSize, Marshal.SizeOf<TranscribeNative.VadParams>());
                if (TranscribeNative.transcribe_vad_run(session, pcm, pcm.Length, ref parameters) != TranscribeNative.StatusOk)
                {
                    throw new SpeechException("The speech detector couldn’t read the audio.");
                }

                var result = new TranscribeNative.VadResult();
                TranscribeNative.transcribe_vad_result_init(ref result);
                RequireStructSize("detector result", TranscribeNative.AbiVadResult, result.StructSize, Marshal.SizeOf<TranscribeNative.VadResult>());
                if (TranscribeNative.transcribe_vad_get_result(session, ref result) != TranscribeNative.StatusOk)
                {
                    throw new SpeechException("The speech detector couldn’t read the audio.");
                }

                if (result.NSegments == 0)
                {
                    return ([], 0);
                }

                var first = DetectedSegment(session, 0);
                var last = DetectedSegment(session, result.NSegments - 1);
                var start = (int)Math.Clamp(first.StartSample, 0, pcm.Length);
                var end = (int)Math.Clamp(last.EndSample, start, pcm.Length);
                return (pcm[start..end], (long)start * 1000 / SampleRate);
            }
            finally
            {
                TranscribeNative.transcribe_vad_session_free(session);
            }
        }
        catch (Exception ex) when (ex is SpeechException or InvalidOperationException or EntryPointNotFoundException)
        {
            Log.Write("Speech", ex);
            return (pcm, 0);
        }
    }

    private static TranscribeNative.VadSegment DetectedSegment(IntPtr session, int index)
    {
        var row = new TranscribeNative.VadSegment();
        TranscribeNative.transcribe_vad_segment_init(ref row);
        RequireStructSize("detector segment", TranscribeNative.AbiVadSegment, row.StructSize, Marshal.SizeOf<TranscribeNative.VadSegment>());
        if (TranscribeNative.transcribe_vad_get_segment(session, index, ref row) != TranscribeNative.StatusOk)
        {
            throw new SpeechException("The speech detector couldn’t read the audio.");
        }

        return row;
    }

    private static SpokenText ReadResult(IntPtr session)
    {
        var text = TranscribeNative.Text(TranscribeNative.transcribe_full_text(session)).Trim();
        var count = TranscribeNative.transcribe_n_segments(session);
        var segments = new List<SpokenSegment>(count);
        for (var index = 0; index < count; index++)
        {
            var row = new TranscribeNative.Segment();
            TranscribeNative.transcribe_segment_init(ref row);
            RequireStructSize("segment", TranscribeNative.AbiSegment, row.StructSize, Marshal.SizeOf<TranscribeNative.Segment>());
            if (TranscribeNative.transcribe_get_segment(session, index, ref row) != TranscribeNative.StatusOk || row.Text == IntPtr.Zero)
            {
                continue;
            }

            segments.Add(new SpokenSegment(row.SpeakerId > 0 ? row.SpeakerId : null, row.T0Ms, row.T1Ms, TranscribeNative.Text(row.Text).Trim()));
        }

        return new SpokenText(text, segments);
    }

    private static IReadOnlyList<SpokenSegment> ReadTurns(IntPtr stream)
    {
        var count = TranscribeNative.transcribe_diarize_n_segments(stream);
        var turns = new List<SpokenSegment>(count);
        for (var index = 0; index < count; index++)
        {
            var row = new TranscribeNative.SpeakerSegment();
            TranscribeNative.transcribe_speaker_segment_init(ref row);
            RequireStructSize("speaker segment", TranscribeNative.AbiSpeakerSegment, row.StructSize, Marshal.SizeOf<TranscribeNative.SpeakerSegment>());
            if (TranscribeNative.transcribe_diarize_get_segment(stream, index, ref row) == TranscribeNative.StatusOk && row.SpeakerId > 0)
            {
                turns.Add(new SpokenSegment(row.SpeakerId, row.T0Ms, row.T1Ms, ""));
            }
        }

        return turns;
    }

    /// <summary>The speaker whose turn overlaps the stretch the most.</summary>
    public int? SpeakerAt(long start, long end)
    {
        lock (_gate)
        {
            int? best = null;
            long bestOverlap = 0;
            foreach (var turn in _meetingTurns)
            {
                var overlap = Math.Min(end, turn.EndMs) - Math.Max(start, turn.StartMs);
                if (overlap > bestOverlap)
                {
                    bestOverlap = overlap;
                    best = turn.Speaker;
                }
            }

            return best;
        }
    }

    private void EndStream()
    {
        if (_meetingStream != IntPtr.Zero)
        {
            TranscribeNative.transcribe_diarize_session_free(_meetingStream);
            _meetingStream = IntPtr.Zero;
        }

        _meetingTurns = [];
    }

    private static LoadedModel Load(ref LoadedModel? slot, string id, string path, int role)
    {
        if (slot is not null && slot.Id == id)
        {
            return slot;
        }

        slot?.Dispose();
        slot = null;
        EnsureBackends();
        if (TranscribeNative.transcribe_model_load_file(path, IntPtr.Zero, out var model) != TranscribeNative.StatusOk)
        {
            throw new SpeechException("Yank couldn’t load the speech model.");
        }

        if ((TranscribeNative.transcribe_model_roles(model) & (uint)role) == 0)
        {
            TranscribeNative.transcribe_model_free(model);
            throw new SpeechException("Yank couldn’t load the speech model.");
        }

        var session = IntPtr.Zero;
        if (role == TranscribeNative.RoleAsr && TranscribeNative.transcribe_session_init(model, IntPtr.Zero, out session) != TranscribeNative.StatusOk)
        {
            TranscribeNative.transcribe_model_free(model);
            throw new SpeechException("Yank couldn’t load the speech model.");
        }

        slot = new LoadedModel(id, model, session);
        return slot;
    }

    private static void EnsureBackends()
    {
        lock (BackendGate)
        {
            if (_backendsReady)
            {
                return;
            }

            if (TranscribeNative.transcribe_init_backends_default() != TranscribeNative.StatusOk)
            {
                throw new SpeechException("Yank couldn’t start its speech engine.");
            }

            _backendsReady = true;
        }
    }

    private sealed class LoadedModel : IDisposable
    {
        public LoadedModel(string id, IntPtr model, IntPtr session)
        {
            Id = id;
            Model = model;
            Session = session;
        }

        public string Id { get; }

        public IntPtr Model { get; }

        public IntPtr Session { get; }

        public void Dispose()
        {
            if (Session != IntPtr.Zero)
            {
                TranscribeNative.transcribe_session_free(Session);
            }

            TranscribeNative.transcribe_model_free(Model);
        }
    }

    /// <summary>
    /// The run parameters for one transcription, with the memory they point at. The person's terms go in as the vocabulary, and the
    /// "sounds like" spellings travel in the Parakeet extension for models that take it.
    /// </summary>
    private sealed class RunOptions : IDisposable
    {
        private readonly List<IntPtr> _allocations = [];

        public RunOptions(LoadedModel loaded, string? language, IReadOnlyList<VocabularyTerm> vocabulary)
        {
            var parameters = new TranscribeNative.RunParams();
            TranscribeNative.transcribe_run_params_init(ref parameters);
            RequireStructSize("run parameters", TranscribeNative.AbiRunParams, parameters.StructSize, Marshal.SizeOf<TranscribeNative.RunParams>());
            if (!string.IsNullOrEmpty(language) && language != SyncedSettings.AutoLanguage)
            {
                parameters.Language = Own(Marshal.StringToCoTaskMemUTF8(language));
            }

            if (vocabulary.Count > 0 && TranscribeNative.transcribe_model_supports(loaded.Model, TranscribeNative.FeatureVocabulary))
            {
                parameters.Vocabulary = OwnStrings(vocabulary.Select(static term => term.Term).ToArray());
                parameters.NVocabulary = vocabulary.Count;
                parameters.Family = SoundsLikeExtension(loaded.Model, vocabulary);
            }

            Parameters = parameters;
        }

        public TranscribeNative.RunParams Parameters { get; }

        public void Dispose()
        {
            foreach (var pointer in _allocations)
            {
                Marshal.FreeCoTaskMem(pointer);
            }

            _allocations.Clear();
        }

        private IntPtr SoundsLikeExtension(IntPtr model, IReadOnlyList<VocabularyTerm> vocabulary)
        {
            var spellings = new List<string>();
            var owners = new List<int>();
            for (var index = 0; index < vocabulary.Count; index++)
            {
                foreach (var spelling in vocabulary[index].SoundsLike)
                {
                    spellings.Add(spelling);
                    owners.Add(index);
                }
            }

            if (spellings.Count == 0 || !TranscribeNative.transcribe_model_accepts_ext_kind(model, TranscribeNative.ExtSlotRun, TranscribeNative.ExtKindParakeetVocabulary))
            {
                return IntPtr.Zero;
            }

            var ext = new TranscribeNative.ParakeetVocabularyExt();
            TranscribeNative.transcribe_parakeet_vocabulary_ext_init(ref ext);
            var size = Marshal.SizeOf<TranscribeNative.ParakeetVocabularyExt>();
            if (ext.Header.Size != (ulong)size)
            {
                throw new InvalidOperationException($"The speech engine's vocabulary extension is {ext.Header.Size} bytes, not the {size} Yank expects.");
            }

            ext.SoundsLike = OwnStrings(spellings.ToArray());
            ext.NSoundsLike = spellings.Count;
            var termBytes = Own(Marshal.AllocCoTaskMem(owners.Count * sizeof(int)));
            Marshal.Copy(owners.ToArray(), 0, termBytes, owners.Count);
            ext.SoundsLikeTerm = termBytes;
            var block = Own(Marshal.AllocCoTaskMem(size));
            Marshal.StructureToPtr(ext, block, fDeleteOld: false);
            return block;
        }

        private IntPtr OwnStrings(string[] values)
        {
            var table = Own(Marshal.AllocCoTaskMem(values.Length * IntPtr.Size));
            for (var index = 0; index < values.Length; index++)
            {
                Marshal.WriteIntPtr(table, index * IntPtr.Size, Own(Marshal.StringToCoTaskMemUTF8(values[index])));
            }

            return table;
        }

        private IntPtr Own(IntPtr pointer)
        {
            _allocations.Add(pointer);
            return pointer;
        }
    }
}
