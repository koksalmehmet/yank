// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;

namespace Yank.Windows;

/// <summary>The meeting as it is recorded: its name, how long it has run, a Stop button, and who said what as the words come in.</summary>
internal sealed class MeetingLiveWindow
{
    private const double WindowWidth = 640;
    private const double WindowHeight = 420;
    private const double TopFraction = 0.3;
    private const double SpeakerWidth = 72;
    private const double TimeWidth = 48;
    private const double DotSize = 8;
    private const string StopGlyph = "";
    private const string SpeakerWord = "Speaker ";

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBlock _title = Widgets.Text("", TypeScale.Input, semibold: true);
    private readonly TextBlock _clock = Widgets.Text("0:00", TypeScale.Body, secondary: true);
    private readonly StackPanel _lines = new();
    private readonly ScrollViewer _scroll;
    private readonly DispatcherTimer _tick = new() { Interval = TimeSpan.FromSeconds(1) };
    private long _startedAt;

    public MeetingLiveWindow(Host host, Action stop)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Card);
        _title.Margin = new Thickness(Space.Md, 0, Space.Md, 0);
        _clock.FontFamily = Theme.Mono;
        _clock.Margin = new Thickness(0, 0, Space.Md, 0);
        var dot = new Ellipse { Width = DotSize, Height = DotSize, Fill = Theme.Danger, VerticalAlignment = VerticalAlignment.Center };

        var stopLabel = Widgets.Text("Stop", TypeScale.Body, semibold: true);
        stopLabel.Foreground = Theme.OnAmber;
        var stopGlyph = new TextBlock { Text = StopGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Body, Foreground = Theme.OnAmber, VerticalAlignment = VerticalAlignment.Center };
        var stopContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm };
        stopContent.Children.Add(stopGlyph);
        stopContent.Children.Add(stopLabel);
        var stopButton = Widgets.Primary("Stop");
        stopButton.Content = stopContent;
        stopButton.HorizontalAlignment = HorizontalAlignment.Right;
        AutomationProperties.SetName(stopButton, "Stop recording");
        stopButton.Click += (_, _) => stop();

        var header = new Grid { Padding = new Thickness(Space.Xl, Space.Lg, Space.Lg, Space.Lg) };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(dot);
        Grid.SetColumn(_title, 1);
        header.Children.Add(_title);
        Grid.SetColumn(_clock, 2);
        header.Children.Add(_clock);
        Grid.SetColumn(stopButton, 3);
        header.Children.Add(stopButton);

        _scroll = new ScrollViewer { Content = _lines, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var rule = new Border { Height = 1, Background = Theme.Rule };
        var layout = new Grid();
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.Children.Add(header);
        Grid.SetRow(rule, 1);
        layout.Children.Add(rule);
        Grid.SetRow(_scroll, 2);
        layout.Children.Add(_scroll);
        AutomationProperties.SetName(layout, "Recording a meeting");

        _window.Content = new Border
        {
            Background = Theme.Panel,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Child = layout,
        };
        _tick.Tick += (_, _) => ShowElapsed();
        _window.AppWindow.Closing += (_, args) =>
        {
            if (!_host.Quitting)
            {
                args.Cancel = true;
            }
        };
    }

    public Window Window => _window;

    /// <summary>Shows the window for a meeting that began at <paramref name="startedAtMs"/> (milliseconds since 1970), without taking the focus from the call.</summary>
    public void Open(string title, long startedAtMs)
    {
        _title.Text = title;
        _startedAt = startedAtMs;
        _lines.Children.Clear();
        ShowElapsed();
        _tick.Start();
        Chrome.PlaceCentered(_window, WindowWidth, WindowHeight, TopFraction);
        _window.AppWindow.Show(false);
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
        _window.AppWindow.Hide();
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
        var who = Widgets.Text(segment.Speaker is int speaker ? SpeakerWord + speaker.ToString(CultureInfo.InvariantCulture) : "", TypeScale.Caption, secondary: true, semibold: true);
        who.VerticalAlignment = VerticalAlignment.Top;
        var text = Widgets.Text(segment.Text, TypeScale.Body);
        text.TextWrapping = TextWrapping.Wrap;
        text.TextTrimming = TextTrimming.None;
        text.VerticalAlignment = VerticalAlignment.Top;
        var time = Widgets.Text(Host.ClockOf(TimeSpan.FromMilliseconds(segment.StartMs)), TypeScale.Caption, secondary: true);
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
