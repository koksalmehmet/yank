// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace Yank.Windows;

internal sealed class HudWindow
{
    private const double MinHudWidth = 220;
    private const double MaxHudWidth = 520;
    private const double MinHudHeight = 44;
    private const double MaxHudHeight = 140;
    private const double HudBottomGap = Space.Xxxl;
    private const int LevelBarCount = 20;
    private const double LevelBarWidth = 2;
    private const double LevelBarMaxHeight = 16;
    private const double LevelBarMinHeight = 3;
    private const double ListeningDotSize = 8;
    private const string ListeningLabel = "Listening";
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBlock _label;
    private readonly Button _undo;
    private readonly StackPanel _row;
    private readonly Ellipse _dot;
    private readonly StackPanel _bars;
    private readonly TextBlock _hint;
    private readonly float[] _levels = new float[LevelBarCount];
    private readonly DispatcherTimer _noticeTimer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds) };
    private readonly DispatcherTimer _undoTimer = new() { Interval = TimeSpan.FromMilliseconds(Metrics.UndoMilliseconds) };
    private Action? _undoAction;
    private string? _undoText;
    private string? _noticeText;

    public HudWindow()
    {
        Chrome.Prepare(_window, WindowRole.Hud);
        _label = Widgets.Text("", TypeScale.Body);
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
        _dot = new Ellipse { Width = ListeningDotSize, Height = ListeningDotSize, Fill = Theme.Danger, VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed };
        _bars = new StackPanel { Orientation = Orientation.Horizontal, Spacing = LevelBarWidth, Height = LevelBarMaxHeight, VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed };
        for (var index = 0; index < LevelBarCount; index++)
        {
            _bars.Children.Add(new Rectangle { Width = LevelBarWidth, Height = LevelBarMinHeight, RadiusX = LevelBarWidth / 2, RadiusY = LevelBarWidth / 2, Fill = Theme.Ink, VerticalAlignment = VerticalAlignment.Center });
        }

        _hint = Widgets.Text("", TypeScale.Small, secondary: true);
        _hint.Visibility = Visibility.Collapsed;
        _row.Children.Add(_dot);
        _row.Children.Add(_bars);
        _row.Children.Add(_label);
        _row.Children.Add(_hint);
        _row.Children.Add(_undo);
        _window.Content = new Border
        {
            Background = Theme.Card,
            BorderBrush = Theme.Divider,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(Radius.Card),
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

    /// <summary>
    /// Shows that Yank is listening: a red dot, the level of the voice, and what to do next. It stays until the next <see cref="Show"/> or <see cref="Hide"/>.
    /// </summary>
    public void ShowListening(string hint)
    {
        _noticeTimer.Stop();
        _noticeText = null;
        _undoTimer.Stop();
        _undoAction = null;
        _undoText = null;
        Array.Clear(_levels);
        DrawLevels();
        _hint.Text = hint;
        Present(ListeningLabel, showUndo: false, listening: true);
    }

    /// <summary>Adds the newest loudness, from 0 to 1, to the bars while listening.</summary>
    public void PushLevel(float level)
    {
        if (_dot.Visibility != Visibility.Visible)
        {
            return;
        }

        Array.Copy(_levels, 1, _levels, 0, LevelBarCount - 1);
        _levels[LevelBarCount - 1] = level;
        DrawLevels();
    }

    private void DrawLevels()
    {
        for (var index = 0; index < LevelBarCount; index++)
        {
            ((Rectangle)_bars.Children[index]).Height = Math.Max(LevelBarMinHeight, _levels[index] * LevelBarMaxHeight);
        }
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

    private void Present(string label, bool showUndo, bool listening = false)
    {
        _label.Text = label;
        var visibility = listening ? Visibility.Visible : Visibility.Collapsed;
        _dot.Visibility = visibility;
        _bars.Visibility = visibility;
        _hint.Visibility = visibility;
        if (listening)
        {
            AutomationProperties.SetName(_label, ListeningLabel + ". " + _hint.Text);
        }
        else
        {
            _label.ClearValue(AutomationProperties.NameProperty);
        }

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
