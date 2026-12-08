// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Yank.Windows;

internal sealed class RowView : Grid
{
    private const double SwatchSize = 14;
    private const double HintGap = 8;
    private const double IconGap = 10;
    private const string EnterGlyph = "↵";
    private const int HexPairLength = 2;
    private static readonly Dictionary<string, string> ShortcutTargets = new(StringComparer.OrdinalIgnoreCase);
    private const int ShortcutTargetCacheLimit = 256;

    private readonly Border _hint;

    public RowView(Entry entry)
    {
        Height = Metrics.PanelRowHeight;
        CornerRadius = new CornerRadius(Metrics.PanelRowRadius);
        Padding = new Thickness(Space.Md + Space.Xxs, 0, Space.Md + Space.Xxs, 0);
        VerticalAlignment = VerticalAlignment.Top;
        AutomationProperties.SetName(this, entry.Detail.Length > 0 ? $"{entry.Title}, {entry.Detail}" : entry.Keyword.Length > 0 ? $"{entry.Title}, {entry.Keyword}" : entry.Title);
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Metrics.PanelIconSize) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var icon = IconFor(entry);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        icon.VerticalAlignment = VerticalAlignment.Center;
        Children.Add(icon);

        var title = Widgets.Text(entry.Title, entry.Icon == RowIcon.Code ? TypeScale.Control : TypeScale.Body);
        if (entry.Icon == RowIcon.Code)
        {
            title.FontFamily = Theme.Mono;
        }

        title.Margin = new Thickness(IconGap, 0, Space.Lg, 0);
        SetColumn(title, 1);
        Children.Add(title);

        var meta = entry.Detail.Length > 0 ? entry.Detail : entry.Keyword;
        if (meta.Length > 0)
        {
            var text = Widgets.Text(meta, TypeScale.Caption, secondary: true);
            if (entry.Detail.Length == 0)
            {
                text.FontFamily = Theme.Mono;
            }

            SetColumn(text, 2);
            Children.Add(text);
        }

        var verb = Widgets.Text(VerbFor(entry), TypeScale.Caption, semibold: true);
        var hint = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Xs, VerticalAlignment = VerticalAlignment.Center };
        hint.Children.Add(verb);
        hint.Children.Add(Widgets.Cap(EnterGlyph));
        _hint = new Border
        {
            Child = hint,
            BorderBrush = Theme.Rule,
            BorderThickness = new Thickness(1, 0, 0, 0),
            Margin = new Thickness(HintGap, Space.Xs, 0, Space.Xs),
            Padding = new Thickness(HintGap, 0, 0, 0),
            Visibility = Visibility.Collapsed,
        };
        SetColumn(_hint, 3);
        Children.Add(_hint);
    }

    public void SetSelected(bool selected)
    {
        Background = selected ? Theme.Selection : Theme.Transparent;
        _hint.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetItemStatus(this, selected ? "Selected" : "");
    }

    private static string VerbFor(Entry entry) => entry.Verb.Length > 0 ? entry.Verb : entry.Kind switch
    {
        EntryKind.Clip or EntryKind.Snippet or EntryKind.Calculation => "Paste",
        EntryKind.Command => "Run",
        EntryKind.Web => "Search",
        EntryKind.Ask or EntryKind.AskLibrary => "Ask",
        _ => "Open",
    };

    private static FrameworkElement IconFor(Entry entry)
    {
        if (entry.Icon == RowIcon.Swatch)
        {
            return new Border
            {
                Width = SwatchSize,
                Height = SwatchSize,
                CornerRadius = new CornerRadius(Radius.Xs),
                Background = new SolidColorBrush(ParseSwatch(entry.Swatch)),
            };
        }

        if (entry.IconPath.Length > 0 && ShellImage(entry) is Image image)
        {
            image.Width = Metrics.PanelIconSize;
            image.Height = Metrics.PanelIconSize;
            return image;
        }

        return new TextBlock
        {
            Text = GlyphFor(entry.Icon),
            FontFamily = Theme.Icons,
            FontSize = TypeScale.Title,
            Foreground = Theme.Secondary,
        };
    }

    private static string GlyphFor(RowIcon icon) => icon switch
    {
        RowIcon.Link => "",
        RowIcon.Text => "",
        RowIcon.Code => "",
        RowIcon.Image => "",
        RowIcon.Globe => "",
        RowIcon.Command => "",
        _ => "",
    };

    private static Color ParseSwatch(string digits) => Color.FromArgb(
        255,
        byte.Parse(digits.AsSpan(0, HexPairLength), NumberStyles.HexNumber, CultureInfo.InvariantCulture),
        byte.Parse(digits.AsSpan(HexPairLength, HexPairLength), NumberStyles.HexNumber, CultureInfo.InvariantCulture),
        byte.Parse(digits.AsSpan(HexPairLength * 2, HexPairLength), NumberStyles.HexNumber, CultureInfo.InvariantCulture));

    private static Image? ShellImage(Entry entry)
    {
        var path = entry.IconPath;
        if (path.EndsWith(".lnk", StringComparison.OrdinalIgnoreCase))
        {
            if (!ShortcutTargets.TryGetValue(path, out var target))
            {
                target = ShellLink.IconTarget(path);
                if (ShortcutTargets.Count >= ShortcutTargetCacheLimit)
                {
                    var oldest = ShortcutTargets.Keys.First();
                    ShortcutTargets.Remove(oldest);
                }

                ShortcutTargets[path] = target;
            }

            path = target;
        }

        var source = Native.ShellIcon(path, entry.Directory);
        return source is null ? null : new Image { Source = source };
    }
}
