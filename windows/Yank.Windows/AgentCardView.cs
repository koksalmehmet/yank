// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace Yank.Windows;

/// <summary>Builds the pages the panel shows for what the person's own agent answered, and for the morning card. Text in a card is shown, never run.</summary>
internal static class AgentCardView
{
    private const double BarHeight = 14;
    private const double BarLabelWidth = 120;
    private const double ChartHeight = 120;
    private const double ChartWidth = 460;
    private const double LineThickness = 2;
    private const string DigestTitle = "This morning";

    public static PanelPageContent Asking(string agentTitle, string question, Action cancel)
    {
        var content = Shell();
        content.Children.Add(Widgets.Text(question, TypeScale.Small, secondary: true));
        content.Children.Add(Widgets.Text("Asking " + agentTitle + "…", TypeScale.Body, strong: true));
        return new PanelPageContent(agentTitle, content) { Dismissed = cancel };
    }

    public static PanelPageContent Card(AgentCard card, string agentTitle, TimeSpan took, Action askAgain, Action<string> copy)
    {
        var layout = new Grid { Padding = new Thickness(Space.Xl, Space.Lg, Space.Xl, Space.Xl), RowSpacing = Space.Lg };
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.Children.Add(new ScrollViewer { Content = BodyView(card.Body), HorizontalScrollBarVisibility = ScrollBarVisibility.Auto });
        var source = agentTitle + " on this PC · " + Math.Max(1, (int)Math.Round(took.TotalSeconds)).ToString(CultureInfo.InvariantCulture) + " s";
        var footer = Widgets.Text(card.Footer is { } line ? line + " · " + source : source, TypeScale.Small, secondary: true);
        Grid.SetRow(footer, 1);
        layout.Children.Add(footer);

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        buttons.Children.Add(CopyButton(card.Body is AgentCardBody.Table ? "Copy as table" : "Copy", card.PlainText, copy));
        foreach (var action in card.Actions)
        {
            buttons.Children.Add(CopyButton(action.Title, action.Copy, copy));
        }

        var again = Widgets.Quiet("Ask again");
        again.Click += (_, _) => askAgain();
        buttons.Children.Add(again);
        Grid.SetRow(buttons, 2);
        layout.Children.Add(buttons);
        return new PanelPageContent(card.Title ?? agentTitle, layout);
    }

    public static PanelPageContent Error(string agentTitle, string message, Action askAgain)
    {
        var content = Shell();
        var text = Widgets.Text(message, TypeScale.Body);
        text.Foreground = Theme.Danger;
        text.TextWrapping = TextWrapping.Wrap;
        content.Children.Add(text);
        var again = Widgets.Quiet("Ask again");
        again.Click += (_, _) => askAgain();
        again.HorizontalAlignment = HorizontalAlignment.Left;
        content.Children.Add(again);
        return new PanelPageContent(agentTitle, content);
    }

    public static PanelPageContent Digest(DigestCard digest)
    {
        var sections = new StackPanel { Spacing = Space.Lg, Padding = new Thickness(Space.Xl, Space.Lg, Space.Xl, Space.Xl) };
        AddDigestSection(sections, "Agents", digest.Runs.Select(static run => run.Title + " · " + PanelSearch.DigestTime(run.At)).ToArray());
        AddDigestSection(sections, "To do", digest.Meetings.SelectMany(static meeting => meeting.Todos.Select(todo => todo + " · " + meeting.Name)).ToArray());
        AddDigestSection(sections, "Saved", digest.Resurfaced.Select(static saved => saved.Name + " · " + PanelSearch.ResurfaceWords(saved.Reason)).ToArray());
        return new PanelPageContent(DigestTitle, new ScrollViewer { Content = sections });
    }

    private static StackPanel Shell() => new()
    {
        Spacing = Space.Lg,
        Padding = new Thickness(Space.Xl, Space.Lg, Space.Xl, Space.Xl),
    };

    private static void AddDigestSection(StackPanel target, string title, IReadOnlyList<string> lines)
    {
        if (lines.Count == 0)
        {
            return;
        }

        var section = new StackPanel { Spacing = Space.Sm };
        section.Children.Add(Widgets.Text(title, TypeScale.Small, secondary: true, strong: true));
        foreach (var line in lines)
        {
            var text = Widgets.Text(line, TypeScale.Body);
            text.TextWrapping = TextWrapping.Wrap;
            section.Children.Add(text);
        }

        target.Children.Add(section);
    }

    private static Button CopyButton(string title, string text, Action<string> copy)
    {
        var button = Widgets.Quiet(title);
        button.Click += (_, _) => copy(text);
        return button;
    }

    private static UIElement BodyView(AgentCardBody body) => body switch
    {
        AgentCardBody.Table table => TableView(table),
        AgentCardBody.ItemList list => ListView(list),
        AgentCardBody.Chart chart => chart.IsLine ? LineView(chart) : BarsView(chart),
        AgentCardBody.Text text => TextView(text.Value),
        _ => TextView(""),
    };

    private static UIElement TextView(string text)
    {
        var block = Widgets.Text(text, TypeScale.Body);
        block.TextWrapping = TextWrapping.Wrap;
        block.IsTextSelectionEnabled = true;
        return block;
    }

    private static UIElement TableView(AgentCardBody.Table table)
    {
        var grid = new Grid { ColumnSpacing = Space.Xl, RowSpacing = Space.Sm };
        AutomationProperties.SetName(grid, "Table");
        foreach (var _ in table.Columns)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        }

        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (var column = 0; column < table.Columns.Count; column++)
        {
            Place(grid, Widgets.Text(table.Columns[column], TypeScale.Small, secondary: true, strong: true), 0, column);
        }

        for (var row = 0; row < table.Rows.Count; row++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            for (var column = 0; column < table.Columns.Count; column++)
            {
                var cell = Widgets.Text(table.Rows[row][column], TypeScale.Body);
                cell.IsTextSelectionEnabled = true;
                Place(grid, cell, row + 1, column);
            }
        }

        return grid;
    }

    private static void Place(Grid grid, FrameworkElement element, int row, int column)
    {
        Grid.SetRow(element, row);
        Grid.SetColumn(element, column);
        grid.Children.Add(element);
    }

    private static UIElement ListView(AgentCardBody.ItemList list)
    {
        var stack = new StackPanel { Spacing = Space.Md };
        foreach (var item in list.Items)
        {
            var row = new StackPanel { Spacing = Space.Xxs };
            row.Children.Add(Widgets.Text(item.Title, TypeScale.Body));
            if (item.Detail is { Length: > 0 } detail)
            {
                row.Children.Add(Widgets.Text(detail, TypeScale.Small, secondary: true));
            }

            stack.Children.Add(row);
        }

        return stack;
    }

    private static UIElement BarsView(AgentCardBody.Chart chart)
    {
        var top = Math.Max(chart.Points.Max(static point => point.Value), 0);
        var stack = new StackPanel { Spacing = Space.Sm };
        AutomationProperties.SetName(stack, "Bar chart");
        foreach (var point in chart.Points)
        {
            var row = new Grid { ColumnSpacing = Space.Md };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(BarLabelWidth) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var label = Widgets.Text(point.Label, TypeScale.Small);
            var share = top <= 0 ? 0 : Math.Max(point.Value, 0) / top;
            var track = new Grid { Height = BarHeight };
            track.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(share, GridUnitType.Star) });
            track.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1 - share, GridUnitType.Star) });
            var bar = new Border { Background = Theme.Highlight, CornerRadius = new CornerRadius(Radius.Swatch) };
            track.Children.Add(bar);
            var value = Widgets.Text(point.Value.ToString("0.##", CultureInfo.CurrentCulture), TypeScale.Small, secondary: true);
            Grid.SetColumn(track, 1);
            Grid.SetColumn(value, 2);
            row.Children.Add(label);
            row.Children.Add(track);
            row.Children.Add(value);
            stack.Children.Add(row);
        }

        return stack;
    }

    private static UIElement LineView(AgentCardBody.Chart chart)
    {
        var low = chart.Points.Min(static point => point.Value);
        var high = chart.Points.Max(static point => point.Value);
        var span = high - low;
        var line = new Polyline { Stroke = Theme.Ink, StrokeThickness = LineThickness };
        for (var index = 0; index < chart.Points.Count; index++)
        {
            var x = chart.Points.Count == 1 ? 0 : index * ChartWidth / (chart.Points.Count - 1);
            var y = span <= 0 ? ChartHeight / 2 : ChartHeight - ((chart.Points[index].Value - low) / span * ChartHeight);
            line.Points.Add(new Point(x, y));
        }

        var canvas = new Canvas { Width = ChartWidth, Height = ChartHeight };
        canvas.Children.Add(line);
        AutomationProperties.SetName(canvas, "Line chart");
        var ends = new Grid { Width = ChartWidth };
        ends.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ends.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ends.Children.Add(Widgets.Text(chart.Points[0].Label, TypeScale.Small, secondary: true));
        var last = Widgets.Text(chart.Points[^1].Label, TypeScale.Small, secondary: true);
        Grid.SetColumn(last, 1);
        ends.Children.Add(last);
        var stack = new StackPanel { Spacing = Space.Sm };
        stack.Children.Add(canvas);
        stack.Children.Add(ends);
        return stack;
    }
}
