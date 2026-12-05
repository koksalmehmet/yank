// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;

namespace Yank.Windows;

internal sealed class HudWindow
{
    private const double MinHudWidth = 220;
    private const double MaxHudWidth = 460;
    private const double MinHudHeight = 44;
    private const double MaxHudHeight = 140;
    private const double HudBottomGap = Space.Xxxl;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBlock _label;
    private readonly Button _undo;
    private readonly StackPanel _row;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds) };
    private Action? _undoAction;

    public HudWindow()
    {
        Chrome.Prepare(_window, WindowRole.Hud);
        _label = Widgets.Text("", TypeScale.Input);
        _label.VerticalAlignment = VerticalAlignment.Center;
        _label.TextWrapping = TextWrapping.Wrap;
        _label.TextTrimming = TextTrimming.None;
        _label.MaxWidth = 340;
        AutomationProperties.SetLiveSetting(_label, AutomationLiveSetting.Polite);
        _undo = Widgets.Quiet("Undo");
        _undo.Click += (_, _) =>
        {
            var action = _undoAction;
            _undoAction = null;
            Hide();
            action?.Invoke();
        };
        _row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = Space.Md,
            Padding = new Thickness(Space.Xl, Space.Md, Space.Lg, Space.Md),
            VerticalAlignment = VerticalAlignment.Center,
        };
        _row.Children.Add(_label);
        _row.Children.Add(_undo);
        _window.Content = new Border
        {
            Background = Theme.Panel,
            BorderBrush = Theme.Rule,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(Radius.Md),
            Child = _row,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
        };
        _timer.Tick += (_, _) =>
        {
            Hide();
            Expired?.Invoke();
        };
        _window.AppWindow.Closing += (_, args) => args.Cancel = true;
    }

    public event Action? Expired;

    public void Show(string label, Action? undo)
    {
        _undoAction = undo;
        _label.Text = label;
        _undo.Visibility = undo is null ? Visibility.Collapsed : Visibility.Visible;
        if (_window.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        _row.Measure(new Size(MaxHudWidth, MaxHudHeight));
        var widthDip = Math.Clamp(Math.Ceiling(_row.DesiredSize.Width) + Space.Md, MinHudWidth, MaxHudWidth);
        var heightDip = Math.Clamp(Math.Ceiling(_row.DesiredSize.Height) + Space.Xs, MinHudHeight, MaxHudHeight);

        Native.GetCursorPos(out var cursor);
        var area = Native.WorkAreaAt(cursor.X, cursor.Y);
        var width = Native.DipToPx(widthDip, area.Dpi);
        var height = Native.DipToPx(heightDip, area.Dpi);
        var left = area.Left + Math.Max(0, (area.Right - area.Left - width) / 2);
        var top = area.Bottom - height - Native.DipToPx(HudBottomGap, area.Dpi);
        _window.AppWindow.MoveAndResize(new global::Windows.Graphics.RectInt32(left, top, width, height));
        _window.Activate();
        FrameworkElementAutomationPeer.FromElement(_label)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        _timer.Stop();
        _timer.Interval = TimeSpan.FromMilliseconds(undo is null ? Metrics.HudMilliseconds : Metrics.UndoMilliseconds);
        _timer.Start();
    }

    public void Hide()
    {
        _timer.Stop();
        _window.AppWindow.Hide();
    }
}
