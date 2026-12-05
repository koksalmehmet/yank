// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;

namespace Yank.Windows;

internal sealed class MenuWindow
{
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly StackPanel _rows = new() { Padding = new Thickness(0, Space.Xs, 0, Space.Xs) };
    private readonly ContentControl _frame;
    private readonly List<(Grid Row, Action Run, string Title)> _items = [];
    private int _selected = -1;
    private bool _open;
    private long _shownAt;

    public MenuWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Menu);
        _frame = new ContentControl
        {
            Background = Theme.Transparent,
            Content = new Border
            {
                Background = Theme.Panel,
                BorderBrush = Theme.Rule,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(Radius.Md),
                Child = _rows,
            },
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        AutomationProperties.SetName(_frame, "Yank menu");
        _frame.PreviewKeyDown += (_, args) => OnKey(args);
        _window.Content = _frame;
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
        _rows.Measure(new Size(Metrics.TrayMenuWidth, double.PositiveInfinity));
        var height = Math.Max(48, Math.Ceiling(_rows.DesiredSize.Height) + Space.Xs);
        var area = Native.WorkAreaAt(x, y);
        Chrome.Place(_window, x, y - Native.DipToPx(height, area.Dpi), Metrics.TrayMenuWidth, height);
        _open = true;
        _shownAt = Environment.TickCount64;
        _frame.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        _window.Activate();
        _frame.Focus(FocusState.Programmatic);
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
        _items.Clear();
        _selected = -1;
        AddItem(_host.Paused ? "Resume" : "Pause capture", "Alt+Click", _host.TogglePause);
        AddItem("Ignore next copy", "", _host.IgnoreNext);
        AddItem("Paste last 5 clips", "", _host.PasteSequence);
        _rows.Children.Add(Line());
        _rows.Children.Add(Status(_host.SyncStatus));
        _rows.Children.Add(Line());
        AddItem("Settings…", "Ctrl+,", _host.ShowSettings);
        AddItem("Quit", "", _host.Quit);
    }

    private void AddItem(string title, string accelerator, Action run)
    {
        var index = _items.Count;
        var row = new Grid { Height = Metrics.ActionRowHeight, Padding = new Thickness(Space.Lg, 0, Space.Lg, 0), Background = Theme.Transparent };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Space.Xxxl) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var glyph = Glyphs.For(title);
        if (glyph is not null)
        {
            glyph.VerticalAlignment = VerticalAlignment.Center;
            row.Children.Add(glyph);
        }

        var label = Widgets.Text(title, TypeScale.Input);
        label.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(label, 1);
        row.Children.Add(label);
        if (accelerator.Length > 0)
        {
            var hint = Widgets.Text(accelerator, TypeScale.Control, secondary: true);
            hint.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(hint, 2);
            row.Children.Add(hint);
        }

        AutomationProperties.SetName(row, accelerator.Length > 0 ? $"{title}, {accelerator}" : title);
        row.PointerPressed += (_, args) =>
        {
            Hide();
            run();
            args.Handled = true;
        };
        row.PointerEntered += (_, _) => SetSelected(index);
        row.PointerExited += (_, _) =>
        {
            if (_selected == index)
            {
                SetSelected(-1);
            }
        };
        _items.Add((row, run, title));
        _rows.Children.Add(row);
    }

    private void SetSelected(int index)
    {
        _selected = index;
        for (var i = 0; i < _items.Count; i++)
        {
            var active = i == _selected;
            _items[i].Row.Background = active ? Theme.Selection : Theme.Transparent;
            AutomationProperties.SetItemStatus(_items[i].Row, active ? "Selected" : "");
        }

        if (_selected >= 0 && _selected < _items.Count)
        {
            AutomationProperties.SetName(_frame, _items[_selected].Title);
            FrameworkElementAutomationPeer.FromElement(_frame)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.Escape)
        {
            args.Handled = true;
            Hide();
            return;
        }

        if (_items.Count == 0)
        {
            return;
        }

        if (args.Key == VirtualKey.Down)
        {
            args.Handled = true;
            SetSelected(_selected < 0 ? 0 : (_selected + 1) % _items.Count);
            return;
        }

        if (args.Key == VirtualKey.Up)
        {
            args.Handled = true;
            SetSelected(_selected <= 0 ? _items.Count - 1 : _selected - 1);
            return;
        }

        if (args.Key is VirtualKey.Enter or VirtualKey.Space && _selected >= 0 && _selected < _items.Count)
        {
            args.Handled = true;
            var run = _items[_selected].Run;
            Hide();
            run();
        }
    }

    private static TextBlock Status(string text)
    {
        var status = Widgets.Text(text, TypeScale.Control, secondary: true);
        status.Margin = new Thickness(36, Space.Sm, Space.Lg, Space.Sm);
        return status;
    }

    private static Border Line() => new() { Height = 1, Margin = new Thickness(Space.Lg, Space.Xs, Space.Lg, Space.Xs), Background = Theme.Rule };
}
