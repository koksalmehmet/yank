// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Foundation;
using Windows.System;

namespace Yank.Windows;

/// <summary>
/// Splits saved text into the paragraphs the reader shows and the sentences read aloud, by the one rule every platform follows
/// (feature contract "Page text and reading position"), so a reading position means the same sentence on every device.
/// </summary>
internal static partial class ReaderText
{
    private const string Terminators = ".!?…";
    private const string FullWidthTerminators = "。！？";
    private const string Closers = "”’\"')]»";
    private const string FullWidthClosers = "」』）】〕》";

    /// <summary>The paragraphs of a text: a blank line splits them, and a single line break inside one is a space.</summary>
    public static IReadOnlyList<string> Paragraphs(string text) =>
        ParagraphBreak().Split(text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n'))
            .Select(static paragraph => LineBreak().Replace(paragraph, " ").Trim())
            .Where(static paragraph => paragraph.Length > 0)
            .ToArray();

    /// <summary>
    /// The sentences of a paragraph. One ends after full stops, question marks, exclamation marks or ellipses and any closing quotes or
    /// brackets that follow, when a space or the paragraph's end comes next. It also ends after the full-width marks 。！？ and any
    /// closing corner or full-width brackets that follow, whether or not a space comes next.
    /// </summary>
    public static IReadOnlyList<string> Sentences(string paragraph)
    {
        var sentences = new List<string>();
        var start = 0;
        var index = 0;
        while (index < paragraph.Length)
        {
            var fullWidth = FullWidthTerminators.Contains(paragraph[index], StringComparison.Ordinal);
            if (!fullWidth && !Terminators.Contains(paragraph[index], StringComparison.Ordinal))
            {
                index++;
                continue;
            }

            var end = index;
            var marks = fullWidth ? FullWidthTerminators : Terminators;
            var closers = fullWidth ? FullWidthClosers : Closers;
            while (end < paragraph.Length && marks.Contains(paragraph[end], StringComparison.Ordinal))
            {
                end++;
            }

            while (end < paragraph.Length && closers.Contains(paragraph[end], StringComparison.Ordinal))
            {
                end++;
            }

            if (fullWidth || end == paragraph.Length || char.IsWhiteSpace(paragraph[end]))
            {
                AddSentence(sentences, paragraph[start..end]);
                start = end;
            }

            index = end;
        }

        AddSentence(sentences, paragraph[start..]);
        return sentences;
    }

    private static void AddSentence(List<string> sentences, string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length > 0)
        {
            sentences.Add(trimmed);
        }
    }

    [GeneratedRegex(@"\n[ \t]*\n\s*", RegexOptions.CultureInvariant)]
    private static partial Regex ParagraphBreak();

    [GeneratedRegex(@"[ \t]*\n[ \t]*", RegexOptions.CultureInvariant)]
    private static partial Regex LineBreak();
}

/// <summary>Reads a saved page or a meeting's notes inside the panel, and opens again where the person stopped.</summary>
internal sealed class PanelReader
{
    private const double ParagraphSpacing = 12;
    private const double ReadingLineHeight = 22;
    private const double LineScrollStep = 48;
    private const string ResumeHint = "Opens where you left off";
    private const string Name = "Reader";
    private const string ReadAloudLabel = "Read aloud";
    private const string StopLabel = "Stop";

    private readonly Border _root;
    private readonly TextBlock _title = Widgets.Text("", TypeScale.Title, semibold: true);
    private readonly TextBlock _meta = Widgets.Text("", TypeScale.Caption, secondary: true);
    private readonly TextBlock _resume = Widgets.Text(ResumeHint, TypeScale.Caption, secondary: true);
    private readonly StackPanel _paragraphs = new() { Spacing = ParagraphSpacing };
    private readonly ScrollViewer _scroll;
    private readonly StackPanel _actions = new() { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
    private readonly Button _summarise = Widgets.Quiet("Summarise");
    private readonly Button _openPage = Widgets.Quiet("Open page");
    private readonly Button _readAloud = Widgets.Quiet(ReadAloudLabel);
    private ReaderContent? _content;
    private int[] _sentenceCounts = [];
    private int _startParagraph;

    public PanelReader(Action<ReaderContent> summarise, Action<string> openAddress, Action<ReaderContent> readAloud)
    {
        _title.TextTrimming = TextTrimming.CharacterEllipsis;
        AutomationProperties.SetHeadingLevel(_title, AutomationHeadingLevel.Level1);
        _scroll = new ScrollViewer { Content = _paragraphs, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(0, 0, Space.Lg, 0) };
        AutomationProperties.SetName(_summarise, "Summarise");
        AutomationProperties.SetName(_openPage, "Open page");
        AutomationProperties.SetName(_readAloud, ReadAloudLabel);
        _readAloud.Click += (_, _) =>
        {
            if (_content is { } content)
            {
                readAloud(content with { StartIndex = SentenceOf(TopParagraph()) });
            }
        };
        _summarise.Click += (_, _) =>
        {
            if (_content is { } content)
            {
                summarise(content);
            }
        };
        _openPage.Click += (_, _) =>
        {
            if (_content?.Address is { } address)
            {
                openAddress(address);
            }
        };

        _actions.Children.Add(_readAloud);
        _actions.Children.Add(_summarise);
        _actions.Children.Add(_openPage);

        var footer = new Grid();
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.Children.Add(_resume);
        Grid.SetColumn(_actions, 1);
        footer.Children.Add(_actions);

        var layout = new Grid { Padding = new Thickness(Space.Xl) };
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var header = new StackPanel { Spacing = Space.Xxs };
        header.Children.Add(_title);
        header.Children.Add(_meta);
        layout.Children.Add(header);
        Grid.SetRow(_scroll, 1);
        _scroll.Margin = new Thickness(0, Space.Lg, 0, Space.Lg);
        layout.Children.Add(_scroll);
        Grid.SetRow(footer, 2);
        layout.Children.Add(footer);

        _root = new Border { Background = Theme.Panel, Child = layout, Visibility = Visibility.Collapsed };
        AutomationProperties.SetName(_root, Name);
    }

    public UIElement Element => _root;

    public bool IsOpen => _root.Visibility == Visibility.Visible;

    /// <summary>The item the reader shows, or null when it is closed.</summary>
    public ReaderContent? Content => IsOpen ? _content : null;

    public void Open(ReaderContent content)
    {
        _content = content;
        _sentenceCounts = content.Paragraphs.Select(static paragraph => Math.Max(1, ReaderText.Sentences(paragraph).Count)).ToArray();
        _title.Text = content.Title;
        _meta.Text = content.Meta;
        _meta.Visibility = content.Meta.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        _resume.Visibility = content.StartIndex > 0 && content.StartIndex < _sentenceCounts.Sum() ? Visibility.Visible : Visibility.Collapsed;
        _summarise.Visibility = content.CanSummarise ? Visibility.Visible : Visibility.Collapsed;
        _openPage.Visibility = content.Address is null ? Visibility.Collapsed : Visibility.Visible;
        _readAloud.Visibility = content.CanReadAloud ? Visibility.Visible : Visibility.Collapsed;
        SetReading(false);
        _paragraphs.Children.Clear();
        foreach (var paragraph in content.Paragraphs)
        {
            _paragraphs.Children.Add(new TextBlock
            {
                Text = paragraph,
                FontFamily = Theme.Sans,
                FontSize = TypeScale.Input,
                LineHeight = ReadingLineHeight,
                Foreground = Theme.Ink,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true,
            });
        }

        _root.Visibility = Visibility.Visible;
        _scroll.ChangeView(null, 0, null, true);
        _startParagraph = ParagraphOf(content.StartIndex);
        if (_startParagraph > 0)
        {
            _paragraphs.LayoutUpdated += ScrollToStart;
        }
    }

    /// <summary>Shows Stop while the open item is being read aloud, and Read aloud otherwise.</summary>
    public void SetReading(bool reading)
    {
        _readAloud.Content = Widgets.Text(reading ? StopLabel : ReadAloudLabel, TypeScale.Body);
        AutomationProperties.SetName(_readAloud, reading ? StopLabel : ReadAloudLabel);
    }

    /// <summary>Closes the reader and returns the sentence at the top, so the next visit can start there.</summary>
    public (string Id, int Index)? Close()
    {
        if (!IsOpen || _content is not { } content)
        {
            return null;
        }

        var index = SentenceOf(TopParagraph());
        _root.Visibility = Visibility.Collapsed;
        _paragraphs.LayoutUpdated -= ScrollToStart;
        _paragraphs.Children.Clear();
        _content = null;
        return (content.Id, index);
    }

    /// <summary>Scrolls the text for a key the panel passed on. The search field keeps the focus while the reader is open.</summary>
    public void Scroll(VirtualKey key)
    {
        var page = Math.Max(_scroll.ViewportHeight - ReadingLineHeight, ReadingLineHeight);
        var offset = _scroll.VerticalOffset;
        var target = key switch
        {
            VirtualKey.Down => offset + LineScrollStep,
            VirtualKey.Up => offset - LineScrollStep,
            VirtualKey.PageDown or VirtualKey.Space => offset + page,
            VirtualKey.PageUp => offset - page,
            VirtualKey.Home => 0,
            VirtualKey.End => _scroll.ScrollableHeight,
            _ => offset,
        };
        _scroll.ChangeView(null, Math.Clamp(target, 0, _scroll.ScrollableHeight), null, false);
    }

    /// <summary>The paragraph the person was reading when they stopped: the first one that ends below the top of the view.</summary>
    private int TopParagraph()
    {
        var top = _scroll.VerticalOffset;
        for (var index = 0; index < _paragraphs.Children.Count; index++)
        {
            var child = (FrameworkElement)_paragraphs.Children[index];
            var start = child.TransformToVisual(_paragraphs).TransformPoint(new Point(0, 0)).Y;
            if (start + child.ActualHeight > top)
            {
                return index;
            }
        }

        return 0;
    }

    /// <summary>The number of the first sentence of a paragraph.</summary>
    private int SentenceOf(int paragraph) => _sentenceCounts.Take(paragraph).Sum();

    /// <summary>The paragraph a sentence is in. A sentence past the end, which means the page was read to the end, is the top.</summary>
    private int ParagraphOf(int sentence)
    {
        var seen = 0;
        for (var paragraph = 0; paragraph < _sentenceCounts.Length; paragraph++)
        {
            seen += _sentenceCounts[paragraph];
            if (sentence < seen)
            {
                return paragraph;
            }
        }

        return 0;
    }

    private void ScrollToStart(object? sender, object e)
    {
        if (_startParagraph >= _paragraphs.Children.Count)
        {
            _paragraphs.LayoutUpdated -= ScrollToStart;
            return;
        }

        var target = (FrameworkElement)_paragraphs.Children[_startParagraph];
        if (target.ActualHeight <= 0)
        {
            return;
        }

        _paragraphs.LayoutUpdated -= ScrollToStart;
        _scroll.ChangeView(null, target.TransformToVisual(_paragraphs).TransformPoint(new Point(0, 0)).Y, null, true);
    }
}
