// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Yank.Windows;

internal sealed class PickerWindow
{
    private const double PickerWidth = 168;
    private const double PickerHeight = 64;
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBlock _hex;
    private readonly ContentControl _frame;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(33) };
    private bool _open;

    public PickerWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Picker);
        _hex = Widgets.Text("#000000", 20, semibold: true);
        _hex.HorizontalAlignment = HorizontalAlignment.Center;
        _hex.VerticalAlignment = VerticalAlignment.Center;
        _frame = new ContentControl
        {
            Background = Theme.Transparent,
            Content = _hex,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
        };
        _frame.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                Hide();
            }
            else if (args.Key == VirtualKey.Enter)
            {
                args.Handled = true;
                _host.ColourChosen(_hex.Text);
            }
        };
        _window.Content = _frame;
        _timer.Tick += (_, _) => Follow();
        _window.AppWindow.Closing += (_, args) =>
        {
            if (!_host.Quitting)
            {
                args.Cancel = true;
                Hide();
            }
        };
    }

    public Window Window => _window;

    public void Show()
    {
        _open = true;
        Follow();
        _timer.Start();
        _window.Activate();
        _frame.Focus(FocusState.Programmatic);
    }

    public void Hide()
    {
        _open = false;
        _timer.Stop();
        _window.AppWindow.Hide();
    }

    private void Follow()
    {
        if (!_open)
        {
            return;
        }

        try
        {
            var (b, g, r) = Native.PixelUnderCursor();
            _hex.Text = "#" + r.ToString("X2") + g.ToString("X2") + b.ToString("X2");
            Native.GetCursorPos(out var cursor);
            Chrome.Place(_window, cursor.X + 16, cursor.Y + 16, PickerWidth, PickerHeight);
        }
        catch (Exception ex)
        {
            Log.Write("Colour", ex);
            _host.ShowHud(ex.Message, undo: false);
            Hide();
        }
    }
}
