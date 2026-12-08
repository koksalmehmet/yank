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
    private readonly DispatcherTimer _noticeTimer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds) };
    private readonly DispatcherTimer _undoTimer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.UndoMilliseconds) };
    private Action? _undoAction;
    private string? _undoText;
    private string? _noticeText;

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
        _undo.Click += (_, _) => _undoAction?.Invoke();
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
        _noticeTimer.Tick += (_, _) =>
        {
            _noticeTimer.Stop();
            _noticeText = null;
            if (_undoAction is not null && _undoText is string undoText)
            {
                Present(undoText, showUndo: true);
            }
            else
            {
                Hide();
            }
        };
        _undoTimer.Tick += (_, _) =>
        {
            _undoTimer.Stop();
            _undoAction = null;
            _undoText = null;
            if (_noticeText is string noticeText && _noticeTimer.IsEnabled)
            {
                Present(noticeText, showUndo: false);
            }
            else
            {
                Hide();
            }

            Expired?.Invoke();
        };
        _window.AppWindow.Closing += (_, args) => args.Cancel = true;
    }

    public event Action? Expired;

    public void Show(string label, Action? undo)
    {
        if (undo is not null)
        {
            _undoAction = undo;
            _undoText = label;
            _noticeTimer.Stop();
            _noticeText = null;
            _undoTimer.Stop();
            _undoTimer.Interval = TimeSpan.FromMilliseconds(Metrics.UndoMilliseconds);
            _undoTimer.Start();
            Present(label, showUndo: true);
            return;
        }

        _noticeText = label;
        _noticeTimer.Stop();
        _noticeTimer.Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds);
        _noticeTimer.Start();
        Present(label, showUndo: _undoAction is not null);
    }

    /// <summary>Shows a line that stays until the next <see cref="Show"/> or <see cref="Hide"/>, for something that is going on.</summary>
    public void ShowStatus(string label)
    {
        _noticeTimer.Stop();
        _noticeText = null;
        Present(label, showUndo: _undoAction is not null);
    }

    public void ShowUndoError(string label)
    {
        _noticeText = label;
        _noticeTimer.Stop();
        _noticeTimer.Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds);
        _noticeTimer.Start();
        if (_undoAction is not null)
        {
            _undoTimer.Stop();
            _undoTimer.Interval = TimeSpan.FromMilliseconds(Metrics.UndoMilliseconds);
            _undoTimer.Start();
        }

        Present(label, showUndo: _undoAction is not null);
    }

    public void ClearUndo()
    {
        _undoTimer.Stop();
        _undoAction = null;
        _undoText = null;
        if (_noticeText is string noticeText && _noticeTimer.IsEnabled)
        {
            Present(noticeText, showUndo: false);
        }
        else
        {
            Hide();
        }
    }

    public void Hide()
    {
        _noticeTimer.Stop();
        _undoTimer.Stop();
        _noticeText = null;
        _undoAction = null;
        _undoText = null;
        _window.AppWindow.Hide();
    }

    private void Present(string label, bool showUndo)
    {
        _label.Text = label;
        _undo.Visibility = showUndo ? Visibility.Visible : Visibility.Collapsed;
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
        if (!_window.AppWindow.IsVisible)
        {
            _window.AppWindow.Show(false);
        }

        FrameworkElementAutomationPeer.FromElement(_label)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }
}
