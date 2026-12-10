// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Yank.Windows;

internal sealed record PanelPageContent(string Title, UIElement Body)
{
    public UIElement? Trailing { get; init; }

    public Control? Focus { get; init; }

    public Action? Dismissed { get; init; }

    public Action? Left { get; init; }
}

/// <summary>A page inside the panel with a back arrow and a title over the search field: an agent's answer, the morning card, a live meeting or a note.</summary>
internal sealed class PanelPage
{
    private const string BackGlyph = "";

    private readonly Grid _header;
    private readonly TextBlock _title = Widgets.Text("", TypeScale.Body, strong: true);
    private readonly ContentControl _trailing = new() { Margin = new Thickness(Space.Md, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly ContentControl _body = new()
    {
        IsTabStop = true,
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch,
    };

    private readonly Border _root;
    private PanelPageContent? _content;

    public PanelPage(Action back)
    {
        _title.Foreground = Theme.OnGround;
        _title.TextTrimming = TextTrimming.CharacterEllipsis;
        AutomationProperties.SetHeadingLevel(_title, AutomationHeadingLevel.Level1);
        _header = BuildHeader(back, _title, _trailing);
        _root = new Border { Background = Theme.Card, Child = _body, Visibility = Visibility.Collapsed };
        _body.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                back();
            }
        };
    }

    public UIElement Element => _root;

    public UIElement Header => _header;

    public bool IsOpen => _root.Visibility == Visibility.Visible;

    public bool Shows(UIElement body) => _content is { } content && ReferenceEquals(content.Body, body);

    /// <summary>The back arrow, the title and what trails it, laid over the panel's search field.</summary>
    public static Grid BuildHeader(Action back, FrameworkElement title, FrameworkElement trailing)
    {
        var backButton = new Button
        {
            Content = new TextBlock { Text = BackGlyph, FontFamily = Theme.Icons, FontSize = TypeScale.Body, Foreground = Theme.OnGround },
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(Space.Xs, Space.Xs, Space.Md, Space.Xs),
            VerticalAlignment = VerticalAlignment.Center,
        };
        Widgets.Flatten(backButton, Theme.Transparent, Theme.Wash);
        AutomationProperties.SetName(backButton, "Back");
        backButton.Click += (_, _) => back();
        var header = new Grid
        {
            Background = Theme.Ground,
            CornerRadius = new CornerRadius(Radius.Identity),
            Padding = new Thickness(Space.Lg, 0, Space.Xl, 0),
            Visibility = Visibility.Collapsed,
        };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(backButton);
        Grid.SetColumn(title, 1);
        header.Children.Add(title);
        Grid.SetColumn(trailing, 2);
        header.Children.Add(trailing);
        return header;
    }

    public void Open(PanelPageContent content)
    {
        var previous = _content;
        _content = content;
        _title.Text = content.Title;
        _trailing.Content = content.Trailing;
        _body.Content = content.Body;
        _header.Visibility = Visibility.Visible;
        _root.Visibility = Visibility.Visible;
        previous?.Left?.Invoke();
        _root.DispatcherQueue.TryEnqueue(() =>
        {
            if (ReferenceEquals(_content, content))
            {
                _root.UpdateLayout();
                (content.Focus ?? _body).Focus(FocusState.Programmatic);
            }
        });
    }

    /// <summary>Closes the page. Going back and closing the panel both count as dismissal.</summary>
    public bool Close()
    {
        if (_content is not { } content)
        {
            return false;
        }

        _content = null;
        _header.Visibility = Visibility.Collapsed;
        _root.Visibility = Visibility.Collapsed;
        _body.Content = null;
        _trailing.Content = null;
        content.Dismissed?.Invoke();
        content.Left?.Invoke();
        return true;
    }
}
