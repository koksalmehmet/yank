// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

internal enum WindowPlacement
{
    LeftHalf,
    RightHalf,
    TopHalf,
    BottomHalf,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,

    /// <summary>Thirds run along the display's long side. On a display taller than wide, left, centre and right are the top, middle and bottom.</summary>
    LeftThird,
    CenterThird,
    RightThird,
    LeftTwoThirds,
    RightTwoThirds,
    Maximize,
    Center,
    NextDisplay,
}

/// <summary>The frame a window had before Yank last moved it, with the invisible borders Windows adds, and whether it was maximised.</summary>
internal sealed record WindowFrame(PixelRect Outer, bool Maximized);

/// <summary>Moves another app's window to a place on its display, and puts it back.</summary>
internal sealed class WindowLayouts
{
    private const int ShowRestore = 9;
    private const int ShowMaximize = 3;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpNoActivate = 0x0010;
    private const int ExtendedFrameBounds = 9;
    private const int ThirdsPerDisplay = 3;
    private const int HalvesPerDisplay = 2;

    private readonly Dictionary<nint, WindowFrame> _before = [];

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowPlacementInfo
    {
        public int Length;
        public int Flags;
        public int ShowCommand;
        public Native.POINT MinPosition;
        public Native.POINT MaxPosition;
        public Native.RECT NormalPosition;
    }

    [DllImport("user32.dll")]
    private static extern bool IsWindow(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsZoomed(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(nint hwnd, int command);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(nint hwnd, nint after, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowPlacement(nint hwnd, ref WindowPlacementInfo placement);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(nint hwnd, int attribute, out Native.RECT value, int size);

    /// <summary>Moves the window to the place. Throws with a message for the person when it cannot be moved.</summary>
    public void Place(nint hwnd, WindowPlacement placement)
    {
        EnsureMovable(hwnd);
        var displays = Displays.All();
        var current = Displays.Of(hwnd);
        var before = CurrentFrame(hwnd);
        var visible = VisibleFrame(hwnd);

        if (placement == WindowPlacement.Maximize)
        {
            Remember(hwnd, before);
            ShowWindow(hwnd, ShowMaximize);
            return;
        }

        Display target = current;
        if (placement == WindowPlacement.NextDisplay)
        {
            if (displays.Count < 2)
            {
                throw new InvalidOperationException("There is only one display.");
            }

            var index = displays.ToList().FindIndex(display => display.Bounds == current.Bounds);
            target = displays[(index + 1) % displays.Count];
        }

        var wanted = TargetFrame(placement, current.Work, target.Work, visible);
        Remember(hwnd, before);
        if (IsZoomed(hwnd))
        {
            ShowWindow(hwnd, ShowRestore);
        }

        MoveVisible(hwnd, wanted, twice: placement == WindowPlacement.NextDisplay);
    }

    /// <summary>Puts the window back where it was before Yank last moved it.</summary>
    public void Restore(nint hwnd)
    {
        EnsureMovable(hwnd);
        if (!_before.Remove(hwnd, out var frame))
        {
            throw new InvalidOperationException("Yank has not moved this window.");
        }

        if (IsZoomed(hwnd))
        {
            ShowWindow(hwnd, ShowRestore);
        }

        MoveOuter(hwnd, frame.Outer, twice: true);
        if (frame.Maximized)
        {
            ShowWindow(hwnd, ShowMaximize);
        }
    }

    /// <summary>Where the window goes, as the visible frame without the invisible borders Windows adds around it.</summary>
    private static PixelRect TargetFrame(WindowPlacement placement, PixelRect screenWork, PixelRect targetWork, PixelRect window)
    {
        switch (placement)
        {
            case WindowPlacement.NextDisplay:
            {
                var width = Math.Min(window.Width, targetWork.Width);
                var height = Math.Min(window.Height, targetWork.Height);
                return Fit(targetWork.Left + (window.Left - screenWork.Left), targetWork.Top + (window.Top - screenWork.Top), width, height, targetWork);
            }

            case WindowPlacement.Center:
            {
                var width = Math.Min(window.Width, screenWork.Width);
                var height = Math.Min(window.Height, screenWork.Height);
                return Fit(screenWork.Left + ((screenWork.Width - width) / 2), screenWork.Top + ((screenWork.Height - height) / 2), width, height, screenWork);
            }

            default:
                return Region(placement, screenWork);
        }
    }

    private static PixelRect Region(WindowPlacement placement, PixelRect work)
    {
        var halfWidth = work.Width / HalvesPerDisplay;
        var halfHeight = work.Height / HalvesPerDisplay;
        var midX = work.Left + halfWidth;
        var midY = work.Top + halfHeight;
        return placement switch
        {
            WindowPlacement.LeftHalf => new PixelRect(work.Left, work.Top, midX, work.Bottom),
            WindowPlacement.RightHalf => new PixelRect(midX, work.Top, work.Right, work.Bottom),
            WindowPlacement.TopHalf => new PixelRect(work.Left, work.Top, work.Right, midY),
            WindowPlacement.BottomHalf => new PixelRect(work.Left, midY, work.Right, work.Bottom),
            WindowPlacement.TopLeft => new PixelRect(work.Left, work.Top, midX, midY),
            WindowPlacement.TopRight => new PixelRect(midX, work.Top, work.Right, midY),
            WindowPlacement.BottomLeft => new PixelRect(work.Left, midY, midX, work.Bottom),
            WindowPlacement.BottomRight => new PixelRect(midX, midY, work.Right, work.Bottom),
            WindowPlacement.LeftThird => Band(work, 0, 1),
            WindowPlacement.CenterThird => Band(work, 1, 1),
            WindowPlacement.RightThird => Band(work, 2, 1),
            WindowPlacement.LeftTwoThirds => Band(work, 0, 2),
            WindowPlacement.RightTwoThirds => Band(work, 1, 2),
            _ => throw new ArgumentOutOfRangeException(nameof(placement), placement, "That place has no fixed area."),
        };
    }

    /// <summary>A run of thirds along the long side of the display, edges computed together so no pixel is lost.</summary>
    private static PixelRect Band(PixelRect work, int firstThird, int thirds)
    {
        var landscape = work.Width >= work.Height;
        var length = landscape ? work.Width : work.Height;
        var start = firstThird * length / ThirdsPerDisplay;
        var end = (firstThird + thirds) * length / ThirdsPerDisplay;
        return landscape
            ? new PixelRect(work.Left + start, work.Top, work.Left + end, work.Bottom)
            : new PixelRect(work.Left, work.Top + start, work.Right, work.Top + end);
    }

    private static PixelRect Fit(int left, int top, int width, int height, PixelRect inside)
    {
        var x = Math.Max(inside.Left, Math.Min(left, inside.Right - width));
        var y = Math.Max(inside.Top, Math.Min(top, inside.Bottom - height));
        return new PixelRect(x, y, x + width, y + height);
    }

    private static void EnsureMovable(nint hwnd)
    {
        if (hwnd == 0 || !IsWindow(hwnd) || !IsWindowVisible(hwnd))
        {
            throw new InvalidOperationException("There is no window to move.");
        }

        if (IsIconic(hwnd))
        {
            throw new InvalidOperationException("That window is minimised.");
        }
    }

    /// <summary>The window's frame and whether it was maximised; a maximised window is remembered by the frame it returns to.</summary>
    private static WindowFrame CurrentFrame(nint hwnd)
    {
        if (IsZoomed(hwnd))
        {
            var placement = new WindowPlacementInfo { Length = Marshal.SizeOf<WindowPlacementInfo>() };
            if (!GetWindowPlacement(hwnd, ref placement))
            {
                throw new InvalidOperationException("That window could not be measured (" + Marshal.GetLastWin32Error() + ").");
            }

            // The placement is in workspace coordinates, which start at the corner of the display's work area, not of the screen.
            var display = Displays.Of(hwnd);
            var shiftX = display.Work.Left - display.Bounds.Left;
            var shiftY = display.Work.Top - display.Bounds.Top;
            var normal = placement.NormalPosition;
            return new WindowFrame(new PixelRect(normal.Left + shiftX, normal.Top + shiftY, normal.Right + shiftX, normal.Bottom + shiftY), Maximized: true);
        }

        return new WindowFrame(OuterFrame(hwnd), Maximized: false);
    }

    private static PixelRect OuterFrame(nint hwnd)
    {
        if (!Native.GetWindowRect(hwnd, out var rect))
        {
            throw new InvalidOperationException("That window could not be measured (" + Marshal.GetLastWin32Error() + ").");
        }

        return new PixelRect(rect.Left, rect.Top, rect.Right, rect.Bottom);
    }

    /// <summary>The frame as the person sees it. Windows adds invisible borders to the frame it reports; the visible one excludes them.</summary>
    private static PixelRect VisibleFrame(nint hwnd)
    {
        var outer = OuterFrame(hwnd);
        if (DwmGetWindowAttribute(hwnd, ExtendedFrameBounds, out var visible, Marshal.SizeOf<Native.RECT>()) != 0)
        {
            return outer;
        }

        return new PixelRect(visible.Left, visible.Top, visible.Right, visible.Bottom);
    }

    /// <summary>Moves the window so its visible frame fills the rectangle.</summary>
    private static void MoveVisible(nint hwnd, PixelRect visibleTarget, bool twice)
    {
        var outer = OuterFrame(hwnd);
        var visible = VisibleFrame(hwnd);
        var left = visibleTarget.Left - (visible.Left - outer.Left);
        var top = visibleTarget.Top - (visible.Top - outer.Top);
        var width = visibleTarget.Width + (outer.Width - visible.Width);
        var height = visibleTarget.Height + (outer.Height - visible.Height);
        MoveOuter(hwnd, new PixelRect(left, top, left + width, top + height), twice);
    }

    private static void MoveOuter(nint hwnd, PixelRect target, bool twice)
    {
        var attempts = twice ? 2 : 1;
        for (var attempt = 0; attempt < attempts; attempt++)
        {
            // A window moved to a display with another scale can resize itself on arrival, so a second pass sets the size again.
            if (!SetWindowPos(hwnd, 0, target.Left, target.Top, target.Width, target.Height, SwpNoZOrder | SwpNoActivate))
            {
                throw new InvalidOperationException("Yank cannot move that window (" + Marshal.GetLastWin32Error() + ").");
            }
        }
    }

    private void Remember(nint hwnd, WindowFrame frame) => _before[hwnd] = frame;
}
