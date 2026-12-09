// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI;

namespace Yank.Windows;

internal sealed class PickerWindow
{
    private const double PickerWidth = 204;
    private const double PickerHeight = 76;
    private const int VkLButton = 0x01;
    private const long ClickGraceMs = 250;
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly Border _swatch;
    private readonly SolidColorBrush _swatchBrush = new(Color.FromArgb(255, 0, 0, 0));
    private readonly TextBlock _hex;
    private readonly ContentControl _frame;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(33) };
    private bool _open;
    private long _shownAt;
    private bool _leftWasDown;

    public PickerWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Picker);
        _swatch = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(Radius.Swatch),
            Background = _swatchBrush,
            BorderBrush = Theme.Divider,
            BorderThickness = new Thickness(1),
            VerticalAlignment = VerticalAlignment.Center,
        };
        _hex = Widgets.Text("#000000", TypeScale.Large, strong: true);
        _hex.VerticalAlignment = VerticalAlignment.Center;
        var topRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = Space.Md,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        topRow.Children.Add(_swatch);
        topRow.Children.Add(_hex);

        var hint = Widgets.Text("Click or Enter · Esc", TypeScale.Small, secondary: true);
        hint.HorizontalAlignment = HorizontalAlignment.Center;

        var content = new StackPanel
        {
            Spacing = Space.Xs,
            Padding = new Thickness(Space.Lg, Space.Md, Space.Lg, Space.Md),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        content.Children.Add(topRow);
        content.Children.Add(hint);

        _frame = new ContentControl
        {
            Background = Theme.Card,
            Content = content,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        _frame.PointerPressed += (_, args) =>
        {
            args.Handled = true;
            _host.ColourChosen(_hex.Text);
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
        _shownAt = Environment.TickCount64;
        _leftWasDown = (Native.GetAsyncKeyState(VkLButton) & 0x8000) != 0;
        _frame.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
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
            _swatchBrush.Color = Color.FromArgb(255, r, g, b);
            _hex.Text = "#" + r.ToString("X2") + g.ToString("X2") + b.ToString("X2");
            var leftDown = (Native.GetAsyncKeyState(VkLButton) & 0x8000) != 0;
            if (leftDown && !_leftWasDown && Environment.TickCount64 - _shownAt >= ClickGraceMs)
            {
                _leftWasDown = true;
                _host.ColourChosen(_hex.Text);
                return;
            }

            _leftWasDown = leftDown;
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
