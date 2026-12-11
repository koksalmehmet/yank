// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;

namespace Yank.Windows;

internal sealed class TrayIcon
{
    private const uint IconId = 1;
    private readonly nint _hwnd;
    private readonly DispatcherTimer _dip = new() { Interval = TimeSpan.FromMilliseconds(Metrics.TrayDipMilliseconds) };
    private nint _icon;
    private bool _paused;
    private bool _recording;
    private const string RecordingTip = "Yank is recording a meeting";
    private const string IdleTip = "Yank";
    private bool _added;
    private bool _visible;

    public TrayIcon(nint hwnd, bool visible)
    {
        _hwnd = hwnd;
        _visible = visible;
        _dip.Tick += (_, _) =>
        {
            _dip.Stop();
            Update(shift: 0);
        };
        Theme.Changed += () => Update(shift: 0);
        Update(shift: 0);
    }

    /// <summary>Shows or hides the icon without forgetting its state. A hidden icon stays hidden through every later update.</summary>
    public void SetVisible(bool visible)
    {
        if (_visible == visible)
        {
            return;
        }

        _visible = visible;
        if (visible)
        {
            Update(shift: 0);
        }
        else
        {
            Remove();
        }
    }

    public void SetPaused(bool paused)
    {
        if (_paused == paused && (_added || !_visible))
        {
            return;
        }

        _paused = paused;
        Update(shift: 0);
    }

    public void SetRecording(bool recording)
    {
        if (_recording == recording)
        {
            return;
        }

        _recording = recording;
        Update(shift: 0);
    }

    public void Dip()
    {
        if (!Motion.Effects)
        {
            return;
        }

        Update(shift: Metrics.TrayDipPixels);
        _dip.Stop();
        _dip.Start();
    }

    public void Remove()
    {
        if (!_added)
        {
            return;
        }

        var data = Data();
        Native.Shell_NotifyIcon(Native.NimDelete, ref data);
        _added = false;
        Native.DestroyIconHandle(_icon);
        _icon = 0;
    }

    private void Update(int shift)
    {
        if (!_visible)
        {
            return;
        }

        var next = Native.BrandIcon(shift, _paused, Theme.Dark, _recording);
        var data = Data();
        data.hIcon = next;
        var ok = Native.Shell_NotifyIcon(_added ? Native.NimModify : Native.NimAdd, ref data);
        if (!ok)
        {
            Log.Write("Tray", new InvalidOperationException("The tray icon was not updated (" + Marshal.GetLastWin32Error() + ")."));
        }
        else
        {
            _added = true;
        }

        Native.DestroyIconHandle(_icon);
        _icon = next;
    }

    private Native.NOTIFYICONDATA Data() => new()
    {
        cbSize = Marshal.SizeOf<Native.NOTIFYICONDATA>(),
        hWnd = _hwnd,
        uID = IconId,
        uFlags = Native.NifMessage | Native.NifIcon | Native.NifTip,
        uCallbackMessage = Native.TrayCallback,
        szTip = _recording ? RecordingTip : IdleTip,
    };
}
