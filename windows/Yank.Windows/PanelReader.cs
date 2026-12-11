// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Data.Pdf;
using Windows.Foundation;
using Windows.Storage;
using Windows.Storage.Streams;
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
    private const string Closers = "”’\"')]»」』）】〕》";

    /// <summary>The paragraphs of a text: a blank line splits them, and a single line break inside one is a space.</summary>
    public static IReadOnlyList<string> Paragraphs(string text) =>
        ParagraphBreak().Split(text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n'))
            .Select(static paragraph => LineBreak().Replace(paragraph, " ").Trim())
            .Where(static paragraph => paragraph.Length > 0)
            .ToArray();

    /// <summary>
    /// The sentences of a paragraph. One ends after a run of full stops, question marks, exclamation marks, ellipses or the full-width
    /// marks 。！？ and any closing quotes or brackets that follow. A run that holds a full-width mark ends the sentence whatever comes
    /// next; any other run does so only when a space or the paragraph's end comes next.
    /// </summary>
    public static IReadOnlyList<string> Sentences(string paragraph)
    {
        var sentences = new List<string>();
        var start = 0;
        var index = 0;
        while (index < paragraph.Length)
        {
            if (!IsEndMark(paragraph[index]))
            {
                index++;
                continue;
            }

            var end = index;
            var fullWidth = false;
            while (end < paragraph.Length && IsEndMark(paragraph[end]))
            {
                fullWidth |= FullWidthTerminators.Contains(paragraph[end], StringComparison.Ordinal);
                end++;
            }

            while (end < paragraph.Length && Closers.Contains(paragraph[end], StringComparison.Ordinal))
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

    private static bool IsEndMark(char mark) =>
        Terminators.Contains(mark, StringComparison.Ordinal) || FullWidthTerminators.Contains(mark, StringComparison.Ordinal);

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

/// <summary>Reads a saved page, a meeting's notes, a voice memo's transcript or a PDF inside the panel, and opens again where the person stopped.</summary>
internal sealed class PanelReader
{
    private const int NoPdfRun = -1;
    private const double ParagraphSpacing = 12;
    private const double SectionSpacing = Space.Sm;
    private const double ReadingLineHeight = 22;
    private const double LineScrollStep = 48;
    private const string ResumeHint = "Opens where you left off";
    private const string MeetingHint = "Written on this PC";
    private const string Name = "Reader";
    private const string ReadAloudLabel = "Read aloud";
    private const string StopLabel = "Stop reading";
    private const string ShowTranscriptLabel = "Show transcript";
    private const string ShowNotesLabel = "Show notes";
    private const string PlayGlyph = "\uE768";
    private const string StopGlyph = "\uE71A";
    private const string MoreGlyph = "\uE712";
    private const string TodoOpenGlyph = "\uE739";
    private const string TodoDoneGlyph = "\uE73A";
    private const string TitleNoteSeparator = " · ";
    private const double PdfPageWidth = 600;
    private const uint PdfRenderScale = 2;
    private const uint PdfPagesPerBatch = 4;
    private const double PdfLoadAheadPixels = 1600;
    private const string PdfFailed = "Yank cannot show this PDF here. Close the reader and choose Open in PDF app.";

    private readonly Border _root;
    private readonly Grid _header;
    private readonly TextBlock _title = Widgets.Text("", TypeScale.Body, strong: true);
    private readonly TextBlock _trailing = Widgets.Text("", TypeScale.Small, secondary: true);
    private readonly TextBlock _meta = Widgets.Text("", TypeScale.Small, secondary: true);
    private readonly TextBlock _hint = Widgets.Text(ResumeHint, TypeScale.Small, secondary: true);
    private readonly StackPanel _paragraphs = new() { Spacing = ParagraphSpacing };
    private readonly ScrollViewer _scroll;
    private readonly StackPanel _actions = new() { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
    private readonly Button _summarise = Widgets.Quiet("Summarise");
    private readonly Button _readAloud = Widgets.Quiet(ReadAloudLabel);
    private readonly Button _transcript = Widgets.Quiet(ShowTranscriptLabel);
    private readonly Button _copyNotes = Widgets.Quiet("Copy notes");
    private readonly Button _more = new();
    private readonly MenuFlyoutItem _openOriginal = new() { Text = "Open original" };
    private readonly MenuFlyoutItem _suggestGroup = new() { Text = "Suggest a group" };
    private readonly MenuFlyout _moreMenu = new();
    private readonly List<MenuFlyoutItem> _providerItems = [];
    private readonly Func<IReadOnlyList<AgentTool>> _otherAgents;
    private readonly Action<string, AgentTool> _summariseWith;
    private ReaderContent? _content;
    private int[] _sentenceCounts = [];
    private int _startParagraph;
    private bool _showsTranscript;
    private PdfDocument? _pdf;
    private uint _pdfNextPage;
    private int _pdfRenderingRun = NoPdfRun;
    private int _pdfRun;

    public PanelReader(Action<ReaderContent> summarise, Action<string> openAddress, Action<ReaderContent> readAloud, Action back, Action<string> suggestGroup, Action<string> copy, Func<IReadOnlyList<AgentTool>> otherAgents, Action<string, AgentTool> summariseWith)
    {
        _otherAgents = otherAgents;
        _summariseWith = summariseWith;
        _title.Foreground = Theme.OnGround;
        _trailing.Foreground = Theme.OnGroundMuted;
        _title.TextTrimming = TextTrimming.CharacterEllipsis;
        AutomationProperties.SetHeadingLevel(_title, AutomationHeadingLevel.Level1);
        _scroll = new ScrollViewer { Content = _paragraphs, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(0, 0, Space.Lg, 0) };
        _scroll.ViewChanged += (_, _) =>
        {
            if (_pdf is not null && NearEnd())
            {
                _ = RenderPdfPagesAsync(_pdfRun);
            }
        };
        AutomationProperties.SetName(_summarise, "Summarise");
        AutomationProperties.SetName(_transcript, ShowTranscriptLabel);
        AutomationProperties.SetName(_copyNotes, "Copy notes");
        SetReading(false);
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
        _transcript.Click += (_, _) =>
        {
            _showsTranscript = !_showsTranscript;
            ShowMeeting();
        };
        _copyNotes.Click += (_, _) =>
        {
            if (_content?.Notes is { } notes)
            {
                copy(notes.NotesText);
            }
        };
        _openOriginal.Click += (_, _) =>
        {
            if (_content?.Address is { } address)
            {
                openAddress(address);
            }
        };
        _suggestGroup.Click += (_, _) =>
        {
            if (_content is { } content)
            {
                suggestGroup(content.Id);
            }
        };
        _more.Content = new TextBlock { Text = MoreGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Small, Foreground = Theme.Ink };
        _more.Background = Theme.Card;
        _more.BorderBrush = Theme.ControlBorder;
        _more.BorderThickness = new Thickness(1);
        _more.CornerRadius = new CornerRadius(Radius.Pill);
        _more.Height = Metrics.ButtonHeight;
        Widgets.Flatten(_more, Theme.Card);
        _more.Padding = new Thickness(Space.Md, 0, Space.Md, 0);
        _moreMenu.Items.Add(_suggestGroup);
        _moreMenu.Items.Add(_openOriginal);
        _more.Flyout = _moreMenu;
        AutomationProperties.SetName(_more, "More");

        _actions.Children.Add(_transcript);
        _actions.Children.Add(_copyNotes);
        _actions.Children.Add(_readAloud);
        _actions.Children.Add(_summarise);
        _actions.Children.Add(_more);

        var footer = new Grid();
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.Children.Add(_hint);
        Grid.SetColumn(_actions, 1);
        footer.Children.Add(_actions);

        _trailing.Margin = new Thickness(Space.Md, 0, 0, 0);
        _header = PanelPage.BuildHeader(back, _title, _trailing);

        var layout = new Grid { Padding = new Thickness(Space.Xl, 0, Space.Xl, Space.Xl) };
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _meta.Margin = new Thickness(Space.Xs, Space.Md, 0, 0);
        layout.Children.Add(_meta);
        Grid.SetRow(_scroll, 1);
        _scroll.Margin = new Thickness(0, Space.Lg, 0, Space.Lg);
        layout.Children.Add(_scroll);
        Grid.SetRow(footer, 2);
        layout.Children.Add(footer);

        _root = new Border { Background = Theme.Card, Child = layout, Visibility = Visibility.Collapsed };
        AutomationProperties.SetName(_root, Name);
    }

    public UIElement Element => _root;

    /// <summary>The back arrow and the title, which the panel puts over its search field while the reader is open.</summary>
    public UIElement Header => _header;

    public bool IsOpen => _root.Visibility == Visibility.Visible;

    /// <summary>The item the reader shows, or null when it is closed.</summary>
    public ReaderContent? Content => IsOpen ? _content : null;

    public void Open(ReaderContent content)
    {
        _content = content;
        _sentenceCounts = content.Paragraphs.Select(static paragraph => Math.Max(1, ReaderText.Sentences(paragraph).Count)).ToArray();
        var meeting = content.Notes is not null;
        _title.Text = content.Title;
        if (meeting && content.Meta.Length > 0)
        {
            _title.Inlines.Add(new Run { Text = TitleNoteSeparator + content.Meta, Foreground = Theme.OnGroundMuted, FontWeight = Microsoft.UI.Text.FontWeights.Normal });
        }

        _trailing.Text = content.Trailing;
        _meta.Text = meeting ? "" : content.Meta;
        _meta.Visibility = _meta.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        _hint.Text = meeting ? MeetingHint : ResumeHint;
        _hint.Visibility = meeting || (content.StartIndex > 0 && content.StartIndex < _sentenceCounts.Sum()) ? Visibility.Visible : Visibility.Collapsed;
        _summarise.Visibility = content.CanSummarise ? Visibility.Visible : Visibility.Collapsed;
        _readAloud.Visibility = content.CanReadAloud ? Visibility.Visible : Visibility.Collapsed;
        _transcript.Visibility = content.Notes is { Transcript.Count: > 0 } ? Visibility.Visible : Visibility.Collapsed;
        _copyNotes.Visibility = meeting ? Visibility.Visible : Visibility.Collapsed;
        _copyNotes.IsEnabled = content.Notes is { NotesText.Length: > 0 };
        _openOriginal.Visibility = content.Address is null ? Visibility.Collapsed : Visibility.Visible;
        _suggestGroup.Visibility = !meeting && content.CanSummarise ? Visibility.Visible : Visibility.Collapsed;
        ShowProviders(content);
        _more.Visibility = content.Address is not null || _suggestGroup.Visibility == Visibility.Visible || _providerItems.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        SetReading(false);
        _header.Visibility = Visibility.Visible;
        _root.Visibility = Visibility.Visible;
        if (content.Notes is { } notes)
        {
            _showsTranscript = notes.IsEmpty && notes.Transcript.Count > 0;
            ShowMeeting();
            return;
        }

        _paragraphs.Children.Clear();
        if (content.PdfPath is { } pdfPath)
        {
            _scroll.ChangeView(null, 0, null, true);
            _ = LoadPdfAsync(pdfPath, ++_pdfRun);
            return;
        }

        foreach (var paragraph in content.Paragraphs)
        {
            _paragraphs.Children.Add(ReadingText(paragraph));
        }

        _scroll.ChangeView(null, 0, null, true);
        _startParagraph = ParagraphOf(content.StartIndex);
        if (_startParagraph > 0)
        {
            _paragraphs.LayoutUpdated += ScrollToStart;
        }
    }

    private void ShowProviders(ReaderContent content)
    {
        foreach (var item in _providerItems)
        {
            _moreMenu.Items.Remove(item);
        }

        _providerItems.Clear();
        if (!content.CanSummarise)
        {
            return;
        }

        foreach (var agent in _otherAgents())
        {
            var choice = agent;
            var item = new MenuFlyoutItem { Text = "Summarise with " + choice.Title };
            item.Click += (_, _) =>
            {
                if (_content is { } shown)
                {
                    _summariseWith(shown.Id, choice);
                }
            };
            _providerItems.Add(item);
            _moreMenu.Items.Add(item);
        }
    }

    /// <summary>Shows Stop reading while the open item is being read aloud, and Read aloud otherwise.</summary>
    public void SetReading(bool reading)
    {
        var label = Widgets.Text(reading ? StopLabel : ReadAloudLabel, TypeScale.Small);
        var glyph = new TextBlock { Text = reading ? StopGlyph : PlayGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Small, Foreground = Theme.Ink, VerticalAlignment = VerticalAlignment.Center };
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm };
        content.Children.Add(glyph);
        content.Children.Add(label);
        _readAloud.Content = content;
        AutomationProperties.SetName(_readAloud, reading ? StopLabel : ReadAloudLabel);
    }

    private static TextBlock ReadingText(string text) => new()
    {
        Text = text,
        FontFamily = Theme.Sans,
        FontSize = TypeScale.Body,
        LineHeight = ReadingLineHeight,
        Foreground = Theme.Ink,
        TextWrapping = TextWrapping.Wrap,
        IsTextSelectionEnabled = true,
    };

    private async Task LoadPdfAsync(string path, int run)
    {
        try
        {
            var file = await StorageFile.GetFileFromPathAsync(path);
            var document = await PdfDocument.LoadFromFileAsync(file);
            if (run != _pdfRun)
            {
                return;
            }

            _pdf = document;
            _pdfNextPage = 0;
            _meta.Text = (_content?.Meta ?? "") + TitleNoteSeparator + document.PageCount.ToString(CultureInfo.InvariantCulture) + (document.PageCount == 1 ? " page" : " pages");
            _meta.Visibility = Visibility.Visible;
            await RenderPdfPagesAsync(run);
        }
        catch (Exception ex) when (ex is COMException or ArgumentException or IOException or UnauthorizedAccessException)
        {
            Log.Write("Pdf", ex);
            if (run == _pdfRun)
            {
                var message = Widgets.Text(PdfFailed, TypeScale.Body, secondary: true);
                message.TextWrapping = TextWrapping.Wrap;
                _paragraphs.Children.Add(message);
            }
        }
    }

    private async Task RenderPdfPagesAsync(int run)
    {
        if (_pdfRenderingRun == run || _pdf is not { } document)
        {
            return;
        }

        _pdfRenderingRun = run;
        try
        {
            for (var drawn = 0; drawn < PdfPagesPerBatch && _pdfNextPage < document.PageCount; drawn++)
            {
                var number = _pdfNextPage++;
                using var page = document.GetPage(number);
                using var stream = new InMemoryRandomAccessStream();
                await page.RenderToStreamAsync(stream, new PdfPageRenderOptions { DestinationWidth = (uint)(PdfPageWidth * PdfRenderScale) });
                if (run != _pdfRun)
                {
                    return;
                }

                stream.Seek(0);
                var bitmap = new BitmapImage();
                await bitmap.SetSourceAsync(stream);
                var image = new Image { Source = bitmap, Width = PdfPageWidth, Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Left };
                AutomationProperties.SetName(image, "Page " + (number + 1).ToString(CultureInfo.InvariantCulture) + " of " + document.PageCount.ToString(CultureInfo.InvariantCulture));
                _paragraphs.Children.Add(image);
            }
        }
        catch (Exception ex) when (ex is COMException or ArgumentException)
        {
            Log.Write("Pdf", ex);
            if (run == _pdfRun)
            {
                _pdfNextPage = document.PageCount;
            }
        }
        finally
        {
            if (_pdfRenderingRun == run)
            {
                _pdfRenderingRun = NoPdfRun;
            }
        }

        if (run == _pdfRun && _pdfNextPage < document.PageCount && NearEnd())
        {
            await RenderPdfPagesAsync(run);
        }
    }

    private bool NearEnd() => _scroll.VerticalOffset + _scroll.ViewportHeight + PdfLoadAheadPixels >= _scroll.ExtentHeight;

    /// <summary>Draws a meeting: its notes in sections, or its transcript.</summary>
    private void ShowMeeting()
    {
        if (_content?.Notes is not { } notes)
        {
            return;
        }

        _transcript.Content = Widgets.Text(_showsTranscript ? ShowNotesLabel : ShowTranscriptLabel, TypeScale.Small);
        AutomationProperties.SetName(_transcript, _showsTranscript ? ShowNotesLabel : ShowTranscriptLabel);
        _paragraphs.Children.Clear();
        if (_showsTranscript)
        {
            foreach (var line in notes.Transcript)
            {
                _paragraphs.Children.Add(ReadingText(line));
            }
        }
        else
        {
            AddSection("Summary", notes.Summary.Length > 0 ? new UIElement[] { ReadingText(notes.Summary) } : Array.Empty<UIElement>());
            AddSection("Decisions", notes.Decisions.Select(ReadingText).ToArray());
            AddSection("To-dos", notes.Todos.Select(TodoRow).ToArray());
        }

        _scroll.ChangeView(null, 0, null, true);
    }

    private void AddSection(string title, IReadOnlyList<UIElement> body)
    {
        if (body.Count == 0)
        {
            return;
        }

        var section = new StackPanel { Spacing = SectionSpacing };
        var heading = Widgets.Section(title);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        section.Children.Add(heading);
        foreach (var item in body)
        {
            section.Children.Add(item);
        }

        _paragraphs.Children.Add(section);
    }

    /// <summary>A to-do: its box, its words, and who it is for and the day it is due, such as "You · Fri".</summary>
    private static Grid TodoRow(ReaderTodo todo)
    {
        var row = new Grid { ColumnSpacing = Space.Md };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var box = new TextBlock { Text = todo.Done ? TodoDoneGlyph : TodoOpenGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Body, Foreground = Theme.Secondary, VerticalAlignment = VerticalAlignment.Center };
        var text = ReadingText(todo.Text);
        Grid.SetColumn(text, 1);
        row.Children.Add(box);
        row.Children.Add(text);
        if (todo.Detail.Length > 0)
        {
            var detail = Widgets.Text(todo.Detail, TypeScale.Small, secondary: true);
            Grid.SetColumn(detail, 2);
            row.Children.Add(detail);
        }

        AutomationProperties.SetName(row, (todo.Done ? "Done: " : "To do: ") + todo.Text + (todo.Detail.Length > 0 ? ", " + todo.Detail : ""));
        return row;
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
        _header.Visibility = Visibility.Collapsed;
        _paragraphs.LayoutUpdated -= ScrollToStart;
        _paragraphs.Children.Clear();
        _pdfRun++;
        _pdf = null;
        _pdfNextPage = 0;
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
