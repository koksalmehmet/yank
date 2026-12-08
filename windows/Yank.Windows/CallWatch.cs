// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>Notices a call: a known calling app that is listening through the microphone right now.</summary>
internal static class CallWatch
{
    private const int EDataCapture = 1;
    private const int ERoleConsole = 0;
    private const int ClsctxAll = 23;
    private const int SessionActive = 1;
    private const string MeetTitlePrefix = "Meet - ";
    private const string MeetAddress = "meet.google.com";

    private static readonly Guid SessionManagerId = new("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");

    /// <summary>Programs that are a calling app by themselves, by process name.</summary>
    private static readonly Dictionary<string, string> CallApps = new(StringComparer.OrdinalIgnoreCase)
    {
        ["zoom"] = "Zoom",
        ["teams"] = "Teams",
        ["ms-teams"] = "Teams",
        ["msteams"] = "Teams",
        ["slack"] = "Slack",
        ["webex"] = "Webex",
        ["webexhost"] = "Webex",
        ["ptoneclk"] = "Webex",
    };

    /// <summary>Browsers, which count as a calling app when a Meet tab is the one showing.</summary>
    private static readonly string[] Browsers = ["chrome", "msedge", "firefox", "brave", "opera", "vivaldi"];

    /// <summary>The calling app that is using the microphone, or null when none is.</summary>
    public static string? Active()
    {
        try
        {
            var enumerator = (AudioCapture.IMMDeviceEnumerator)new AudioCapture.MMDeviceEnumeratorComObject();
            if (enumerator.GetDefaultAudioEndpoint(EDataCapture, ERoleConsole, out var device) < 0)
            {
                return null;
            }

            var iid = SessionManagerId;
            if (device.Activate(ref iid, ClsctxAll, IntPtr.Zero, out var activated) < 0)
            {
                return null;
            }

            var manager = (IAudioSessionManager2)activated;
            if (manager.GetSessionEnumerator(out var sessions) < 0 || sessions.GetCount(out var count) < 0)
            {
                return null;
            }

            var own = Environment.ProcessId;
            for (var index = 0; index < count; index++)
            {
                if (sessions.GetSession(index, out var raw) < 0)
                {
                    continue;
                }

                var session = (IAudioSessionControl2)raw;
                if (session.GetState(out var state) < 0 || state != SessionActive || session.GetProcessId(out var processId) < 0 || processId == own)
                {
                    continue;
                }

                if (CallOf((int)processId) is { } call)
                {
                    return call;
                }
            }

            return null;
        }
        catch (Exception ex) when (ex is COMException or InvalidCastException)
        {
            Log.Write("CallWatch", ex);
            return null;
        }
    }

    private static string? CallOf(int processId)
    {
        string name;
        try
        {
            using var process = Process.GetProcessById(processId);
            name = process.ProcessName;
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception)
        {
            return null;
        }

        if (CallApps.TryGetValue(name, out var label))
        {
            return label;
        }

        return Browsers.Contains(name, StringComparer.OrdinalIgnoreCase) && ShowsMeet(name) ? "Meet" : null;
    }

    /// <summary>Whether a window of this browser has the title of a Google Meet page: "Meet - " first, or the meet.google.com address. A browser's sound often comes from a helper without a window, so every process of that name is asked.</summary>
    private static bool ShowsMeet(string browser)
    {
        foreach (var process in Process.GetProcessesByName(browser))
        {
            try
            {
                if (IsMeetTitle(process.MainWindowTitle))
                {
                    return true;
                }
            }
            catch (Exception ex) when (ex is InvalidOperationException or Win32Exception)
            {
                continue;
            }
            finally
            {
                process.Dispose();
            }
        }

        return false;
    }

    private static bool IsMeetTitle(string title) =>
        title.StartsWith(MeetTitlePrefix, StringComparison.Ordinal) || title.Contains(MeetAddress, StringComparison.OrdinalIgnoreCase);

    [ComImport]
    [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionManager2
    {
        [PreserveSig]
        int GetAudioSessionControl(IntPtr audioSessionGuid, int streamFlags, [MarshalAs(UnmanagedType.IUnknown)] out object control);

        [PreserveSig]
        int GetSimpleAudioVolume(IntPtr audioSessionGuid, int streamFlags, [MarshalAs(UnmanagedType.IUnknown)] out object volume);

        [PreserveSig]
        int GetSessionEnumerator(out IAudioSessionEnumerator sessions);

        [PreserveSig]
        int RegisterSessionNotification(IntPtr notification);

        [PreserveSig]
        int UnregisterSessionNotification(IntPtr notification);

        [PreserveSig]
        int RegisterDuckNotification(IntPtr sessionId, IntPtr notification);

        [PreserveSig]
        int UnregisterDuckNotification(IntPtr notification);
    }

    [ComImport]
    [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionEnumerator
    {
        [PreserveSig]
        int GetCount(out int count);

        [PreserveSig]
        int GetSession(int index, [MarshalAs(UnmanagedType.IUnknown)] out object session);
    }

    /// <summary>IAudioSessionControl2, which starts with the nine methods of IAudioSessionControl.</summary>
    [ComImport]
    [Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl2
    {
        [PreserveSig]
        int GetState(out int state);

        [PreserveSig]
        int GetDisplayName(out IntPtr name);

        [PreserveSig]
        int SetDisplayName(IntPtr name, IntPtr eventContext);

        [PreserveSig]
        int GetIconPath(out IntPtr path);

        [PreserveSig]
        int SetIconPath(IntPtr path, IntPtr eventContext);

        [PreserveSig]
        int GetGroupingParam(out Guid grouping);

        [PreserveSig]
        int SetGroupingParam(ref Guid grouping, IntPtr eventContext);

        [PreserveSig]
        int RegisterAudioSessionNotification(IntPtr events);

        [PreserveSig]
        int UnregisterAudioSessionNotification(IntPtr events);

        [PreserveSig]
        int GetSessionIdentifier(out IntPtr identifier);

        [PreserveSig]
        int GetSessionInstanceIdentifier(out IntPtr identifier);

        [PreserveSig]
        int GetProcessId(out uint processId);

        [PreserveSig]
        int IsSystemSoundsSession();

        [PreserveSig]
        int SetDuckingPreference(int optOut);
    }
}
