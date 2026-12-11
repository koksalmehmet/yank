// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>A rectangle in screen pixels.</summary>
internal readonly record struct PixelRect(int Left, int Top, int Right, int Bottom)
{
    public int Width => Right - Left;

    public int Height => Bottom - Top;
}

/// <summary>One display: its full area, the part not covered by the taskbar, and its scale.</summary>
internal sealed record Display(PixelRect Bounds, PixelRect Work, uint Dpi);

internal static class Displays
{
    private const uint DefaultToNearest = 2;
    private const uint DefaultDpi = 96;
    private const int EffectiveDpi = 0;

    private delegate bool MonitorEnumProc(nint monitor, nint dc, nint rect, nint data);

    [DllImport("user32.dll")]
    private static extern nint MonitorFromPoint(Native.POINT point, uint flags);

    [DllImport("user32.dll")]
    private static extern nint MonitorFromWindow(nint hwnd, uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool GetMonitorInfo(nint monitor, ref MonitorInfo info);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EnumDisplayMonitors(nint dc, nint clip, MonitorEnumProc callback, nint data);

    [DllImport("shcore.dll")]
    private static extern int GetDpiForMonitor(nint monitor, int type, out uint dpiX, out uint dpiY);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MonitorInfo
    {
        public int cbSize;
        public Native.RECT rcMonitor;
        public Native.RECT rcWork;
        public uint dwFlags;
    }

    public static Display At(int x, int y) => Read(MonitorFromPoint(new Native.POINT { X = x, Y = y }, DefaultToNearest));

    public static Display Of(nint hwnd) => Read(MonitorFromWindow(hwnd, DefaultToNearest));

    /// <summary>Every display, left to right and then top to bottom.</summary>
    public static IReadOnlyList<Display> All()
    {
        var found = new List<Display>();
        Exception? failure = null;
        var listed = EnumDisplayMonitors(0, 0, (monitor, _, _, _) =>
        {
            try
            {
                found.Add(Read(monitor));
                return true;
            }
            catch (InvalidOperationException ex)
            {
                failure = ex;
                return false;
            }
        }, 0);
        if (failure is not null)
        {
            throw failure;
        }

        if (!listed || found.Count == 0)
        {
            throw new InvalidOperationException("The displays could not be listed (" + Marshal.GetLastWin32Error() + ").");
        }

        return found.OrderBy(static display => display.Bounds.Left).ThenBy(static display => display.Bounds.Top).ToArray();
    }

    private static Display Read(nint monitor)
    {
        var info = new MonitorInfo { cbSize = Marshal.SizeOf<MonitorInfo>() };
        if (monitor == 0 || !GetMonitorInfo(monitor, ref info))
        {
            throw new InvalidOperationException("The monitor layout could not be read.");
        }

        var dpi = GetDpiForMonitor(monitor, EffectiveDpi, out var dpiX, out _) == 0 && dpiX > 0 ? dpiX : DefaultDpi;
        return new Display(Rect(info.rcMonitor), Rect(info.rcWork), dpi);
    }

    private static PixelRect Rect(Native.RECT rect) => new(rect.Left, rect.Top, rect.Right, rect.Bottom);
}
