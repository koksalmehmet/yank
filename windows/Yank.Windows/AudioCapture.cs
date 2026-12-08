// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>Turns audio of any rate and channel count into 16 kHz mono by averaging, which also keeps high tones from folding back as noise.</summary>
internal sealed class SpeechResampler
{
    private readonly double _ratio;
    private readonly List<float> _pending = [];
    private double _next;

    public SpeechResampler(int sourceRate)
    {
        _ratio = (double)sourceRate / SpeechEngine.SampleRate;
    }

    /// <summary>Takes mono samples at the source rate and returns the 16 kHz samples they complete.</summary>
    public float[] Push(ReadOnlySpan<float> mono)
    {
        foreach (var sample in mono)
        {
            _pending.Add(sample);
        }

        var output = new List<float>();
        while (_next + _ratio <= _pending.Count)
        {
            var from = _next;
            var to = _next + _ratio;
            double sum = 0;
            for (var index = (int)from; index < (int)Math.Ceiling(to); index++)
            {
                var low = Math.Max(from, index);
                var high = Math.Min(to, index + 1);
                sum += _pending[index] * (high - low);
            }

            output.Add((float)(sum / _ratio));
            _next = to;
        }

        var consumed = (int)_next;
        if (consumed > 0)
        {
            _pending.RemoveRange(0, consumed);
            _next -= consumed;
        }

        return output.ToArray();
    }
}

/// <summary>
/// Listens to the default microphone, or with <c>loopback</c> to what the default speakers play, through WASAPI. It takes the audio in
/// the device's own format and hands over 16 kHz mono floats on a background thread.
/// </summary>
internal sealed class AudioCapture : IDisposable
{
    private const int EDataRender = 0;
    private const int EDataCapture = 1;
    private const int ERoleConsole = 0;
    private const int ClsctxAll = 23;
    private const int ShareModeShared = 0;
    private const int StreamFlagLoopback = 0x00020000;
    private const uint BufferFlagSilent = 0x2;
    private const long BufferDurationHns = 10_000_000;
    private const int PollMilliseconds = 20;
    private const int StartWaitMilliseconds = 5000;
    private const int StopWaitMilliseconds = 2000;
    private const ushort FormatPcm = 1;
    private const ushort FormatFloat = 3;
    private const ushort FormatExtensible = 0xFFFE;
    private const int ExtensibleSubformatOffset = 24;
    private const int Pcm16Bits = 16;
    private const int Pcm24Bits = 24;
    private const int Pcm32Bits = 32;
    private const float Pcm16Scale = 32768f;
    private const float Pcm24Scale = 8388608f;
    private const float Pcm32Scale = 2147483648f;

    private static readonly Guid AudioClientId = new("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");

    private readonly bool _loopback;
    private readonly ManualResetEventSlim _stop = new(false);
    private Thread? _thread;

    public AudioCapture(bool loopback)
    {
        _loopback = loopback;
    }

    /// <summary>Called on the capture thread with the next 16 kHz mono samples.</summary>
    public event Action<float[]>? Samples;

    /// <summary>Starts listening. Returns once the device is running, or throws when it cannot be reached.</summary>
    public void Start()
    {
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _thread = new Thread(() => Run(started)) { IsBackground = true, Name = _loopback ? "Yank speakers" : "Yank microphone" };
        _thread.SetApartmentState(ApartmentState.MTA);
        _thread.Start();
        if (!started.Task.Wait(StartWaitMilliseconds))
        {
            _stop.Set();
            throw new SpeechException(_loopback ? "Yank couldn’t reach the speakers." : "Yank couldn’t reach the microphone.");
        }

        started.Task.GetAwaiter().GetResult();
    }

    public void Stop()
    {
        _stop.Set();
        _thread?.Join(StopWaitMilliseconds);
        _thread = null;
    }

    public void Dispose()
    {
        Stop();
        _stop.Dispose();
    }

    private void Run(TaskCompletionSource started)
    {
        IAudioClient? client = null;
        IntPtr format = IntPtr.Zero;
        try
        {
            var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
            Check(enumerator.GetDefaultAudioEndpoint(_loopback ? EDataRender : EDataCapture, ERoleConsole, out var device));
            var iid = AudioClientId;
            Check(device.Activate(ref iid, ClsctxAll, IntPtr.Zero, out var activated));
            client = (IAudioClient)activated;
            Check(client.GetMixFormat(out format));
            var layout = ReadFormat(format);
            Check(client.Initialize(ShareModeShared, _loopback ? StreamFlagLoopback : 0, BufferDurationHns, 0, format, IntPtr.Zero));
            var captureId = typeof(IAudioCaptureClient).GUID;
            Check(client.GetService(ref captureId, out var service));
            var capture = (IAudioCaptureClient)service;
            Check(client.Start());
            started.TrySetResult();
            Pump(client, capture, layout);
        }
        catch (Exception ex)
        {
            // Nothing may escape a background thread's start delegate: Windows maps a blocked microphone to UnauthorizedAccessException.
            Log.Write("Audio", ex);
            started.TrySetException(new SpeechException(_loopback ? "Yank couldn’t reach the speakers." : "Yank couldn’t reach the microphone. Check that desktop apps may use it in Windows privacy settings.", ex));
        }
        finally
        {
            if (client is not null)
            {
                _ = client.Stop();
            }

            if (format != IntPtr.Zero)
            {
                Marshal.FreeCoTaskMem(format);
            }
        }
    }

    private void Pump(IAudioClient client, IAudioCaptureClient capture, FormatLayout layout)
    {
        var resampler = new SpeechResampler(layout.Rate);
        while (!_stop.Wait(PollMilliseconds))
        {
            Check(capture.GetNextPacketSize(out var frames));
            while (frames > 0)
            {
                Check(capture.GetBuffer(out var data, out var count, out var flags, out _, out _));
                var mono = (flags & BufferFlagSilent) != 0 ? new float[count] : ToMono(data, (int)count, layout);
                Check(capture.ReleaseBuffer(count));
                var converted = resampler.Push(mono);
                if (converted.Length > 0)
                {
                    Samples?.Invoke(converted);
                }

                Check(capture.GetNextPacketSize(out frames));
            }
        }
    }

    private static float[] ToMono(IntPtr data, int frames, FormatLayout layout)
    {
        var mono = new float[frames];
        var frameBytes = layout.BlockAlign;
        var raw = new byte[frames * frameBytes];
        Marshal.Copy(data, raw, 0, raw.Length);
        var bytesPerSample = layout.Bits / 8;
        for (var frame = 0; frame < frames; frame++)
        {
            float sum = 0;
            for (var channel = 0; channel < layout.Channels; channel++)
            {
                sum += Sample(raw, (frame * frameBytes) + (channel * bytesPerSample), layout);
            }

            mono[frame] = sum / layout.Channels;
        }

        return mono;
    }

    private static float Sample(byte[] raw, int offset, FormatLayout layout) => (layout.IsFloat, layout.Bits) switch
    {
        (true, Pcm32Bits) => BitConverter.ToSingle(raw, offset),
        (false, Pcm16Bits) => BitConverter.ToInt16(raw, offset) / Pcm16Scale,
        (false, Pcm24Bits) => (((raw[offset + 2] << 24) | (raw[offset + 1] << 16) | (raw[offset] << 8)) >> 8) / Pcm24Scale,
        (false, Pcm32Bits) => BitConverter.ToInt32(raw, offset) / Pcm32Scale,
        _ => throw new SpeechException("Yank can’t read this audio device’s format."),
    };

    private static FormatLayout ReadFormat(IntPtr format)
    {
        var tag = (ushort)Marshal.ReadInt16(format, 0);
        var channels = Marshal.ReadInt16(format, 2);
        var rate = Marshal.ReadInt32(format, 4);
        var blockAlign = Marshal.ReadInt16(format, 12);
        var bits = Marshal.ReadInt16(format, 14);
        if (tag == FormatExtensible)
        {
            tag = (ushort)Marshal.ReadInt32(format, ExtensibleSubformatOffset);
        }

        if (tag is not (FormatPcm or FormatFloat) || channels <= 0 || rate <= 0 || blockAlign <= 0)
        {
            throw new SpeechException("Yank can’t read this audio device’s format.");
        }

        return new FormatLayout(tag == FormatFloat, channels, rate, blockAlign, bits);
    }

    private static void Check(int result)
    {
        if (result < 0)
        {
            Marshal.ThrowExceptionForHR(result);
        }
    }

    private sealed record FormatLayout(bool IsFloat, int Channels, int Rate, int BlockAlign, int Bits);

    [ComImport]
    [Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal sealed class MMDeviceEnumeratorComObject
    {
    }

    [ComImport]
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        [PreserveSig]
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);

        [PreserveSig]
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice endpoint);

        [PreserveSig]
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);

        [PreserveSig]
        int RegisterEndpointNotificationCallback(IntPtr client);

        [PreserveSig]
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [ComImport]
    [Guid("D666063F-1587-4E43-81F1-B948E807363F")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        [PreserveSig]
        int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object interfacePointer);

        [PreserveSig]
        int OpenPropertyStore(int access, out IntPtr properties);

        [PreserveSig]
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);

        [PreserveSig]
        int GetState(out int state);
    }

    [ComImport]
    [Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioClient
    {
        [PreserveSig]
        int Initialize(int shareMode, int streamFlags, long bufferDuration, long periodicity, IntPtr format, IntPtr audioSessionGuid);

        [PreserveSig]
        int GetBufferSize(out uint frames);

        [PreserveSig]
        int GetStreamLatency(out long latency);

        [PreserveSig]
        int GetCurrentPadding(out uint frames);

        [PreserveSig]
        int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);

        [PreserveSig]
        int GetMixFormat(out IntPtr format);

        [PreserveSig]
        int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);

        [PreserveSig]
        int Start();

        [PreserveSig]
        int Stop();

        [PreserveSig]
        int Reset();

        [PreserveSig]
        int SetEventHandle(IntPtr eventHandle);

        [PreserveSig]
        int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }

    [ComImport]
    [Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioCaptureClient
    {
        [PreserveSig]
        int GetBuffer(out IntPtr data, out uint frames, out uint flags, out ulong devicePosition, out ulong qpcPosition);

        [PreserveSig]
        int ReleaseBuffer(uint frames);

        [PreserveSig]
        int GetNextPacketSize(out uint frames);
    }
}
