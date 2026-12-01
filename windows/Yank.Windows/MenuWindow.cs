// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Yank.Windows;

internal sealed class MenuWindow
{
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly StackPanel _rows = new();
    private bool _open;
    private long _shownAt;

    public MenuWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Menu);
        _window.Content = new Border
        {
            Background = Theme.Transparent,
            Child = _rows,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
        };
        _window.Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated && _open && Environment.TickCount64 - _shownAt >= Metrics.DeactivateGraceMilliseconds)
            {
                Hide();
            }
        };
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

    public void Show(int x, int y)
    {
        Rebuild();
        const double height = 248;
        var area = Native.WorkAreaAt(x, y);
        Chrome.Place(_window, x, y - Native.DipToPx(height, area.Dpi), Metrics.TrayMenuWidth, height);
        _open = true;
        _shownAt = Environment.TickCount64;
        if (_window.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        _window.Activate();
    }

    public void Hide()
    {
        if (!_open)
        {
            return;
        }

        _open = false;
        _window.AppWindow.Hide();
    }

    private void Rebuild()
    {
        _rows.Children.Clear();
        _rows.Children.Add(Item(_host.Paused ? "Resume" : "Pause capture", "Alt+Click", _host.TogglePause));
        _rows.Children.Add(Item("Ignore next copy", "", _host.IgnoreNext));
        _rows.Children.Add(Item("Paste sequence", "", _host.PasteSequence));
        _rows.Children.Add(Line());
        _rows.Children.Add(Status(_host.SyncStatus));
        _rows.Children.Add(Line());
        _rows.Children.Add(Item("Settings…", "Ctrl+,", _host.ShowSettings));
        _rows.Children.Add(Item("Quit", "", _host.Quit));
    }

    private Grid Item(string title, string accelerator, Action run)
    {
        var row = new Grid { Height = 32, Padding = new Thickness(12, 0, 12, 0) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(24) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var glyph = Glyphs.For(title);
        if (glyph is not null)
        {
            glyph.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(glyph);
        }

        var label = Widgets.Text(title, 14);
        label.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(label, 1);
        row.Children.Add(label);
        if (accelerator.Length > 0)
        {
            var hint = Widgets.Text(accelerator, 12, secondary: true);
            hint.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(hint, 2);
            row.Children.Add(hint);
        }

        row.PointerPressed += (_, args) =>
        {
            Hide();
            run();
            args.Handled = true;
        };
        row.PointerEntered += (_, _) => row.Background = Theme.Selection;
        row.PointerExited += (_, _) => row.Background = Theme.Transparent;
        return row;
    }

    private static TextBlock Status(string text)
    {
        var status = Widgets.Text(text, 12, secondary: true);
        status.Margin = new Thickness(36, 6, 12, 6);
        return status;
    }

    private static Border Line() => new() { Height = 1, Margin = new Thickness(12, 4, 12, 4), Background = Theme.Rule };
}
