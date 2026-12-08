// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>
/// The parts of transcribe.cpp's C API that Yank uses, declared from docs/transcribe-cpp/include (commit 5c01a045). The library is the
/// transcribe.dll that sits next to Yank.exe. Each struct is checked against the size the library reports before it is used.
/// </summary>
internal static class TranscribeNative
{
    public const string Library = "transcribe";

    public const int StatusOk = 0;
    public const int StatusUnsupportedLanguage = 10;
    public const int StatusInputTooLong = 17;
    public const int StatusOutputTruncated = 18;
    public const int StatusOutputRepetition = 19;

    public const int RoleAsr = 1 << 0;
    public const int RoleDiarize = 1 << 1;
    public const int RoleVad = 1 << 3;

    public const int FeatureVocabulary = 7;
    public const int ExtSlotRun = 0;
    public const uint ExtKindParakeetVocabulary = 0x42564B50u;

    public const int AbiRunParams = 2;
    public const int AbiSegment = 6;
    public const int AbiSpeakerSegment = 14;
    public const int AbiDiarizeInfo = 16;
    public const int AbiVadSessionParams = 25;
    public const int AbiVadParams = 26;
    public const int AbiVadResult = 27;
    public const int AbiVadSegment = 28;

    [StructLayout(LayoutKind.Sequential)]
    public struct Ext
    {
        public ulong Size;
        public uint Kind;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RunParams
    {
        public ulong StructSize;
        public int Task;
        public int Timestamps;
        public int Pnc;
        public int Itn;
        public int Diarize;
        public IntPtr Language;
        public IntPtr TargetLanguage;
        public byte KeepSpecialTags;
        public IntPtr Family;
        public int SpecKDrafts;
        public IntPtr Vocabulary;
        public int NVocabulary;
        public IntPtr Prompt;
        public IntPtr Prefix;
        public int TranscriptStyle;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct ParakeetVocabularyExt
    {
        public Ext Header;
        public float Boost;
        public IntPtr SoundsLike;
        public IntPtr SoundsLikeTerm;
        public int NSoundsLike;
        public IntPtr ContextualTerms;
        public int NContextualTerms;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct Segment
    {
        public ulong StructSize;
        public long T0Ms;
        public long T1Ms;
        public int FirstWord;
        public int NWords;
        public int FirstToken;
        public int NTokens;
        public IntPtr Text;
        public int SpeakerId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SpeakerSegment
    {
        public ulong StructSize;
        public long T0Ms;
        public long T1Ms;
        public int SpeakerId;
        public float P;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DiarizeInfo
    {
        public ulong StructSize;
        public int SampleRate;
        public int MaxSpeakers;
        public byte SupportsStreaming;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct VadParams
    {
        public ulong StructSize;
        public double Threshold;
        public double NegThreshold;
        public int MinSpeechMs;
        public int MinSilenceMs;
        public int SpeechPadMs;
        public int MaxSpeechMs;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct VadResult
    {
        public ulong StructSize;
        public int NProbs;
        public long FirstFrame;
        public int NSegments;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct VadSegment
    {
        public ulong StructSize;
        public long StartSample;
        public long EndSample;
    }

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr transcribe_version();

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr transcribe_status_string(int status);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern UIntPtr transcribe_abi_struct_size(int which);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_init_backends_default();

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_model_load_file([MarshalAs(UnmanagedType.LPUTF8Str)] string path, IntPtr parameters, out IntPtr model);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_model_free(IntPtr model);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern uint transcribe_model_roles(IntPtr model);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.U1)]
    public static extern bool transcribe_model_supports(IntPtr model, int feature);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.U1)]
    public static extern bool transcribe_model_accepts_ext_kind(IntPtr model, int slot, uint kind);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_session_init(IntPtr model, IntPtr parameters, out IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_session_free(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_run_params_init(ref RunParams parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_run(IntPtr session, float[] pcm, int sampleCount, ref RunParams parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr transcribe_full_text(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_n_segments(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_segment_init(ref Segment segment);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_get_segment(IntPtr session, int index, ref Segment segment);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_parakeet_vocabulary_ext_init(ref ParakeetVocabularyExt ext);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_diarize_info_init(ref DiarizeInfo info);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_get_info(IntPtr model, ref DiarizeInfo info);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_session_init(IntPtr model, IntPtr parameters, out IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_diarize_session_free(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_run(IntPtr session, float[] pcm, int sampleCount, IntPtr parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_stream_begin(IntPtr session, IntPtr parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_stream_feed(IntPtr session, float[] pcm, int sampleCount);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_stream_flush(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_diarize_stream_reset(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_n_segments(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_speaker_segment_init(ref SpeakerSegment segment);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_diarize_get_segment(IntPtr session, int index, ref SpeakerSegment segment);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_vad_session_init(IntPtr model, IntPtr parameters, out IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_vad_session_free(IntPtr session);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_vad_params_init(ref VadParams parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_vad_run(IntPtr session, float[] pcm, int sampleCount, ref VadParams parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_vad_result_init(ref VadResult result);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_vad_get_result(IntPtr session, ref VadResult result);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern void transcribe_vad_segment_init(ref VadSegment segment);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    public static extern int transcribe_vad_get_segment(IntPtr session, int index, ref VadSegment segment);

    public static string Text(IntPtr pointer) => pointer == IntPtr.Zero ? "" : Marshal.PtrToStringUTF8(pointer) ?? "";

    public static string StatusText(int status) => Text(transcribe_status_string(status));

    /// <summary>Whether a status still leaves a usable result: a cut-off or repetitive decode keeps what it wrote.</summary>
    public static bool KeepsResult(int status) => status is StatusOk or StatusOutputTruncated or StatusOutputRepetition;

    /// <summary>Stops when the library and Yank disagree about how big a struct is, because a wrong layout would corrupt memory.</summary>
    public static void RequireSize(string name, int which, int managedSize)
    {
        var native = (long)transcribe_abi_struct_size(which);
        if (native != 0 && native != managedSize)
        {
            throw new InvalidOperationException($"The speech engine's {name} is {native} bytes, not the {managedSize} Yank expects.");
        }
    }
}
