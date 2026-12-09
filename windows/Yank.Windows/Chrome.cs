// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Yank.Windows;

internal enum WindowRole
{
    Panel,
    Menu,
    Hud,
    Toast,
    Settings,
    Anchor,
    Picker,
    Capture,
    Card,
    Note,
}

internal static class Chrome
{
    public static nint Handle(Window window) => WinRT.Interop.WindowNative.GetWindowHandle(window);

    public static void Prepare(Window window, WindowRole role)
    {
        var hwnd = Handle(window);
        var switcher = role is WindowRole.Settings or WindowRole.Note;
        var presenter = OverlappedPresenter.Create();
        presenter.SetBorderAndTitleBar(switcher, switcher);
        presenter.IsResizable = switcher;
        presenter.IsMaximizable = switcher;
        presenter.IsMinimizable = switcher;
        presenter.IsAlwaysOnTop = role is WindowRole.Panel or WindowRole.Menu or WindowRole.Hud or WindowRole.Toast or WindowRole.Picker or WindowRole.Capture or WindowRole.Card;
        window.AppWindow.SetPresenter(presenter);
        if (role == WindowRole.Settings)
        {
            window.ExtendsContentIntoTitleBar = true;
        }

        if (role != WindowRole.Capture)
        {
            window.SystemBackdrop = switcher ? new MicaBackdrop() : new DesktopAcrylicBackdrop();
        }

        Native.Style(hwnd, hideFromTaskbar: !switcher, noActivate: role is WindowRole.Hud or WindowRole.Toast or WindowRole.Anchor);
        if (role != WindowRole.Capture)
        {
            if (ClipRadius(role) is double radius)
            {
                window.AppWindow.Changed += (_, args) =>
                {
                    if (args.DidSizeChange)
                    {
                        Native.ClipRounded(hwnd, radius);
                    }
                };
            }
            else
            {
                Native.Round(hwnd);
            }
        }

        SetIcon(window);
        if (role == WindowRole.Anchor)
        {
            window.AppWindow.MoveAndResize(new RectInt32(-32000, -32000, 1, 1));
        }
    }

    private static double? ClipRadius(WindowRole role) => role switch
    {
        WindowRole.Panel => Radius.Block,
        WindowRole.Menu or WindowRole.Hud or WindowRole.Toast or WindowRole.Card or WindowRole.Picker => Radius.Card,
        _ => null,
    };

    public static void SetIcon(Window window)
    {
        if (!File.Exists(Paths.WindowIconFile))
        {
            return;
        }

        try
        {
            window.AppWindow.SetIcon(Paths.WindowIconFile);
        }
        catch (Exception ex)
        {
            Log.Write("Icon", ex);
        }
    }

    public static void Place(Window window, int x, int y, double widthDip, double heightDip)
    {
        var area = Native.WorkAreaAt(x, y);
        var width = Native.DipToPx(widthDip, area.Dpi);
        var height = Native.DipToPx(heightDip, area.Dpi);
        var left = Math.Clamp(x, area.Left, Math.Max(area.Left, area.Right - width));
        var top = Math.Clamp(y, area.Top, Math.Max(area.Top, area.Bottom - height));
        window.AppWindow.MoveAndResize(new RectInt32(left, top, width, height));
    }

    public static void PlaceCentered(Window window, double widthDip, double heightDip, double topFraction)
    {
        Native.GetCursorPos(out var cursor);
        var area = Native.WorkAreaAt(cursor.X, cursor.Y);
        var width = Native.DipToPx(widthDip, area.Dpi);
        var height = Native.DipToPx(heightDip, area.Dpi);
        var left = area.Left + Math.Max(0, (area.Right - area.Left - width) / 2);
        var span = Math.Max(0, area.Bottom - area.Top - height);
        var top = area.Top + (int)Math.Round(span * topFraction);
        window.AppWindow.MoveAndResize(new RectInt32(left, top, width, height));
    }

    public static void ResizeHeight(Window window, double heightDip)
    {
        var area = Native.WorkAreaAt(window.AppWindow.Position.X, window.AppWindow.Position.Y);
        var size = window.AppWindow.Size;
        window.AppWindow.Resize(new SizeInt32(size.Width, Native.DipToPx(heightDip, area.Dpi)));
    }
}
