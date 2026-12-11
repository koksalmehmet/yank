// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;

namespace Yank.Windows;

/// <summary>The meeting as it is recorded, as a page of the panel: how long it has run, a Stop button, and who said what as the words come in.</summary>
internal sealed class MeetingLiveView
{
    private const double SpeakerWidth = 72;
    private const double TimeWidth = 48;
    private const double DotSize = 8;
    private const string StopGlyph = "\uE71A";

    private readonly TextBlock _clock = Widgets.Text("0:00", TypeScale.Small, secondary: true);
    private readonly StackPanel _lines = new();
    private readonly ScrollViewer _scroll;
    private readonly StackPanel _trailing = new() { Orientation = Orientation.Horizontal, Spacing = Space.Md, VerticalAlignment = VerticalAlignment.Center };
    private readonly DispatcherTimer _tick = new() { Interval = TimeSpan.FromSeconds(1) };
    private long _startedAt;

    public MeetingLiveView(Action stop)
    {
        _clock.FontFamily = Theme.Mono;
        _clock.Foreground = Theme.OnGroundMuted;
        var dot = new Ellipse { Width = DotSize, Height = DotSize, Fill = Theme.Danger, VerticalAlignment = VerticalAlignment.Center };

        var stopLabel = Widgets.Text("Stop", TypeScale.Small, strong: true);
        stopLabel.Foreground = Theme.Canvas;
        var stopGlyph = new TextBlock { Text = StopGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Small, Foreground = Theme.Canvas, VerticalAlignment = VerticalAlignment.Center };
        var stopContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm };
        stopContent.Children.Add(stopGlyph);
        stopContent.Children.Add(stopLabel);
        var stopButton = Widgets.Primary("Stop");
        stopButton.Content = stopContent;
        AutomationProperties.SetName(stopButton, "Stop recording");
        stopButton.Click += (_, _) => stop();

        _trailing.Children.Add(dot);
        _trailing.Children.Add(_clock);
        _trailing.Children.Add(stopButton);
        _scroll = new ScrollViewer { Content = _lines, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        AutomationProperties.SetName(_scroll, "Recording a meeting");
        _tick.Tick += (_, _) => ShowElapsed();
    }

    public UIElement Body => _scroll;

    public PanelPageContent Page(string title) => new(title, _scroll) { Trailing = _trailing };

    /// <summary>Starts the clock for a meeting that began at <paramref name="startedAtMs"/> (milliseconds since 1970) and empties the transcript.</summary>
    public void Open(long startedAtMs)
    {
        _startedAt = startedAtMs;
        _lines.Children.Clear();
        ShowElapsed();
        _tick.Start();
    }

    /// <summary>Adds the words that were just written down, and scrolls to them.</summary>
    public void Add(IReadOnlyList<SpokenSegment> segments)
    {
        foreach (var segment in segments)
        {
            _lines.Children.Add(LineFor(segment));
        }

        _lines.UpdateLayout();
        _scroll.ChangeView(null, _scroll.ScrollableHeight, null, true);
    }

    public void Close()
    {
        _tick.Stop();
        _lines.Children.Clear();
    }

    private void ShowElapsed() =>
        _clock.Text = Host.ClockOf(TimeSpan.FromMilliseconds(Math.Max(0, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - _startedAt)));

    private static Grid LineFor(SpokenSegment segment)
    {
        var row = new Grid { Padding = new Thickness(Space.Xl, Space.Sm, Space.Xl, Space.Sm), ColumnSpacing = Space.Lg };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(SpeakerWidth) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(TimeWidth) });
        var who = Widgets.Text(segment.Speaker is { } speaker ? MeetingSession.SpeakerName(speaker) : "", TypeScale.Small, secondary: true, strong: true);
        who.VerticalAlignment = VerticalAlignment.Top;
        var text = Widgets.Text(segment.Text, TypeScale.Small);
        text.TextWrapping = TextWrapping.Wrap;
        text.TextTrimming = TextTrimming.None;
        text.VerticalAlignment = VerticalAlignment.Top;
        var time = Widgets.Text(Host.ClockOf(TimeSpan.FromMilliseconds(segment.StartMs)), TypeScale.Small, secondary: true);
        time.FontFamily = Theme.Mono;
        time.HorizontalAlignment = HorizontalAlignment.Right;
        time.VerticalAlignment = VerticalAlignment.Top;
        row.Children.Add(who);
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        Grid.SetColumn(time, 2);
        row.Children.Add(time);
        AutomationProperties.SetName(row, (who.Text.Length > 0 ? who.Text + ": " : "") + segment.Text);
        return row;
    }
}
