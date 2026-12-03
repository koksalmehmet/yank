// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Yank.Windows;

internal sealed class HudWindow
{
    private const double HudWidth = 280;
    private const double HudHeight = 44;
    private const double HudBottomGap = 24;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBlock _label;
    private readonly Button _undo;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds) };
    private Action? _undoAction;

    public HudWindow()
    {
        Chrome.Prepare(_window, WindowRole.Hud);
        _label = Widgets.Text("", 14);
        _label.VerticalAlignment = VerticalAlignment.Center;
        _undo = Widgets.Quiet("Undo");
        _undo.Click += (_, _) =>
        {
            var action = _undoAction;
            _undoAction = null;
            Hide();
            action?.Invoke();
        };
        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            Padding = new Thickness(16, 0, 8, 0),
            VerticalAlignment = VerticalAlignment.Center,
        };
        row.Children.Add(_label);
        row.Children.Add(_undo);
        _window.Content = new Border
        {
            Background = Theme.Transparent,
            CornerRadius = new CornerRadius(Metrics.Corner),
            Child = row,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
        };
        _timer.Tick += (_, _) => Hide();
        _window.AppWindow.Closing += (_, args) => args.Cancel = true;
    }

    public void Show(string label, Action? undo)
    {
        _undoAction = undo;
        _label.Text = label;
        _undo.Visibility = undo is null ? Visibility.Collapsed : Visibility.Visible;
        if (_window.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        Native.GetCursorPos(out var cursor);
        var area = Native.WorkAreaAt(cursor.X, cursor.Y);
        var width = Native.DipToPx(HudWidth, area.Dpi);
        var height = Native.DipToPx(HudHeight, area.Dpi);
        var left = area.Left + Math.Max(0, (area.Right - area.Left - width) / 2);
        var top = area.Bottom - height - Native.DipToPx(HudBottomGap, area.Dpi);
        _window.AppWindow.MoveAndResize(new global::Windows.Graphics.RectInt32(left, top, width, height));
        _window.Activate();
        _timer.Stop();
        _timer.Start();
    }

    public void Hide()
    {
        _timer.Stop();
        _window.AppWindow.Hide();
    }
}
