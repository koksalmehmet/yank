// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Windows.Foundation;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Yank.Windows;

internal sealed class ResultList : Grid
{
    private const double RealizeMargin = 480;
    private const double DividerHeight = 9;
    private const double DividerInset = 4;
    private const double BarInset = 12;

    private readonly Grid _layer = new() { VerticalAlignment = VerticalAlignment.Top };
    private readonly Border _bar;
    private readonly TextBlock _liveStatus;
    private readonly Spring _barY;
    private readonly DispatcherTimer _stagger = new() { Interval = TimeSpan.FromSeconds(Motion.FrameSeconds) };
    private readonly List<Entry> _entries = [];
    private readonly List<Item> _items = [];

    private sealed record Item(double Top, double Height, Entry? Entry, string Heading, int Row);
    private readonly List<int> _rowItems = [];
    private readonly Dictionary<int, FrameworkElement> _realized = [];
    private readonly List<(int Row, FrameworkElement Element)> _waiting = [];
    private Rect _viewport = Rect.Empty;
    private string _identity = "";
    private int _selected;
    private bool _staggering;
    private long _staggerStarted;

    public ResultList()
    {
        _bar = new Border
        {
            Width = 3,
            Height = 16,
            Background = Theme.AccentInk,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            IsHitTestVisible = false,
        };
        _liveStatus = new TextBlock
        {
            Opacity = 0,
            Height = 0,
            Width = 0,
            IsHitTestVisible = false,
        };
        AutomationProperties.SetLiveSetting(_liveStatus, AutomationLiveSetting.Polite);
        _barY = new Spring(BarInset);
        _barY.Changed += value => _bar.Margin = new Thickness(0, value, 0, 0);
        _stagger.Tick += (_, _) => Reveal();
        EffectiveViewportChanged += (_, args) =>
        {
            _viewport = args.EffectiveViewport;
            Realize();
        };
        Children.Add(_layer);
        Children.Add(_bar);
        Children.Add(_liveStatus);
    }

    public event Action? RowInvoked;

    public event Action<Entry?>? SelectionChanged;

    public event Action<double>? ScrollTo;

    public double ContentHeight { get; private set; }

    public int Count => _entries.Count;

    public Entry? Current => _entries.Count == 0 || _selected < 0 || _selected >= _entries.Count ? null : _entries[_selected];

    public FrameworkElement? CurrentElement
    {
        get
        {
            if (_selected < 0 || _selected >= _rowItems.Count)
            {
                return null;
            }

            var itemIndex = _rowItems[_selected];
            return _realized.TryGetValue(itemIndex, out var element) ? element : Create(itemIndex);
        }
    }

    public void Clear()
    {
        _identity = "";
        _entries.Clear();
        Reset();
        _selected = 0;
        ContentHeight = 0;
        _layer.Height = 0;
        _bar.Visibility = Visibility.Collapsed;
        SelectionChanged?.Invoke(null);
    }

    public void Set(IReadOnlyList<Entry> entries, bool scrollToSelection = false)
    {
        var identity = string.Join('\n', entries.Select(entry => entry.Id));
        var animate = Motion.Effects && identity != _identity;
        _identity = identity;
        _entries.Clear();
        _entries.AddRange(entries);
        Reset();
        double y = 0;
        var section = "";
        foreach (var entry in entries)
        {
            if (entry.DividerBefore)
            {
                _items.Add(new Item(y, DividerHeight, null, "", -1));
                y += DividerHeight;
            }

            if (entry.Section.Length > 0 && entry.Section != section)
            {
                section = entry.Section;
                _items.Add(new Item(y, Metrics.SectionHeight, null, section, -1));
                y += Metrics.SectionHeight;
            }

            _rowItems.Add(_items.Count);
            _items.Add(new Item(y, Metrics.RowHeight, entry, "", _rowItems.Count - 1));
            y += Metrics.RowHeight;
        }

        ContentHeight = y;
        _layer.Height = y;
        if (_selected >= _entries.Count)
        {
            _selected = Math.Max(0, _entries.Count - 1);
        }

        _staggering = animate;
        _staggerStarted = Environment.TickCount64;
        if (animate)
        {
            _stagger.Start();
        }

        Realize();
        Paint();
        if (scrollToSelection)
        {
            BringSelectionIntoView();
        }
    }

    public void NoteVisible(double offset, double height)
    {
        if (height <= 0)
        {
            return;
        }

        _viewport = new Rect(0, offset, 0, height);
        Realize();
    }

    public void Move(int delta) => Select(_selected + delta);

    public void Select(int index)
    {
        if (_entries.Count == 0)
        {
            return;
        }

        _selected = Math.Clamp(index, 0, _entries.Count - 1);
        Paint();
        BringSelectionIntoView();
    }

    private void BringSelectionIntoView()
    {
        if (ScrollTo is null || _selected < 0 || _selected >= _rowItems.Count)
        {
            return;
        }

        var item = _items[_rowItems[_selected]];
        var top = _viewport.IsEmpty ? 0 : _viewport.Y;
        var height = !_viewport.IsEmpty && _viewport.Height > 0 ? _viewport.Height : Metrics.MaxLauncherHeight;
        var bottom = top + height;
        double? target = null;
        if (item.Top < top)
        {
            target = item.Top;
        }
        else if (item.Top + item.Height > bottom)
        {
            target = Math.Max(0, item.Top + item.Height - height);
        }

        if (target is double offset)
        {
            ScrollTo(offset);
        }
    }

    private void Reset()
    {
        _stagger.Stop();
        _staggering = false;
        _waiting.Clear();
        _items.Clear();
        _rowItems.Clear();
        _realized.Clear();
        _layer.Children.Clear();
    }

    private void Realize()
    {
        var hasViewport = !_viewport.IsEmpty && _viewport.Height > 0;
        var top = hasViewport ? _viewport.Y - RealizeMargin : 0;
        var bottom = hasViewport ? _viewport.Y + _viewport.Height + RealizeMargin : Metrics.MaxLauncherHeight + RealizeMargin;
        foreach (var index in _realized.Keys.ToList())
        {
            var item = _items[index];
            if (item.Top + item.Height < top || item.Top > bottom)
            {
                _layer.Children.Remove(_realized[index]);
                _realized.Remove(index);
            }
        }

        for (var index = FirstEndingAfter(top); index < _items.Count && _items[index].Top <= bottom; index++)
        {
            if (!_realized.ContainsKey(index))
            {
                Create(index);
            }
        }
    }

    private int FirstEndingAfter(double top)
    {
        var low = 0;
        var high = _items.Count;
        while (low < high)
        {
            var middle = (low + high) / 2;
            if (_items[middle].Top + _items[middle].Height < top)
            {
                low = middle + 1;
            }
            else
            {
                high = middle;
            }
        }

        return low;
    }

    private FrameworkElement Create(int itemIndex)
    {
        var item = _items[itemIndex];
        FrameworkElement element;
        if (item.Entry is Entry entry)
        {
            var row = BuildRow(entry);
            var rowIndex = item.Row;
            row.Background = rowIndex == _selected ? Theme.Selection : Theme.Transparent;
            row.Margin = new Thickness(0, item.Top, 0, 0);
            row.PointerPressed += (_, args) =>
            {
                Select(rowIndex);
                RowInvoked?.Invoke();
                args.Handled = true;
            };
            HoldForStagger(rowIndex, row);
            element = row;
        }
        else if (item.Heading.Length > 0)
        {
            var heading = Widgets.Text(item.Heading, 12, secondary: true, semibold: true);
            heading.Height = Metrics.SectionHeight;
            heading.Margin = new Thickness(16, item.Top, 12, 0);
            element = heading;
        }
        else
        {
            element = new Border
            {
                Height = 1,
                Margin = new Thickness(BarInset, item.Top + DividerInset, BarInset, 0),
                Background = Theme.Rule,
            };
        }

        element.VerticalAlignment = VerticalAlignment.Top;
        _layer.Children.Add(element);
        _realized[itemIndex] = element;
        return element;
    }

    private void HoldForStagger(int rowIndex, FrameworkElement row)
    {
        if (!_staggering || rowIndex >= Motion.StaggeredRows || Environment.TickCount64 - _staggerStarted >= rowIndex * Motion.RowStaggerMilliseconds)
        {
            return;
        }

        row.Opacity = 0;
        row.RenderTransform = new TranslateTransform { Y = Motion.RowOffset };
        _waiting.Add((rowIndex, row));
    }

    private void Reveal()
    {
        var elapsed = Environment.TickCount64 - _staggerStarted;
        for (var index = _waiting.Count - 1; index >= 0; index--)
        {
            var (row, element) = _waiting[index];
            if (elapsed >= row * Motion.RowStaggerMilliseconds)
            {
                element.Opacity = 1;
                element.RenderTransform = null;
                _waiting.RemoveAt(index);
            }
        }

        if (elapsed >= Motion.StaggeredRows * Motion.RowStaggerMilliseconds)
        {
            _staggering = false;
            _stagger.Stop();
        }
    }

    private void Paint()
    {
        _bar.Visibility = _entries.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        foreach (var (index, element) in _realized)
        {
            if (_items[index].Row >= 0 && element is Panel row)
            {
                var isSelected = _items[index].Row == _selected;
                row.Background = isSelected ? Theme.Selection : Theme.Transparent;
                AutomationProperties.SetItemStatus(row, isSelected ? "Selected" : "");
            }
        }

        if (_selected >= 0 && _selected < _rowItems.Count)
        {
            _barY.MoveTo(_items[_rowItems[_selected]].Top + BarInset);
        }

        var current = Current;
        if (current is not null)
        {
            _liveStatus.Text = current.Detail.Length > 0 ? $"{current.Title}, {current.Detail}" : current.Title;
            FrameworkElementAutomationPeer.FromElement(_liveStatus)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }

        SelectionChanged?.Invoke(current);
    }

    private static Grid BuildRow(Entry entry)
    {
        var row = new Grid { Height = Metrics.RowHeight, Background = Theme.Transparent };
        AutomationProperties.SetName(row, entry.Detail.Length > 0 ? $"{entry.Title}, {entry.Detail}" : entry.Title);
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(16) });
        var column = 1;
        var icon = IconFor(entry);
        if (icon is not null)
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(32) });
            icon.Width = Metrics.IconSize;
            icon.Height = Metrics.IconSize;
            icon.VerticalAlignment = VerticalAlignment.Center;
            icon.HorizontalAlignment = HorizontalAlignment.Left;
            Grid.SetColumn(icon, column);
            row.Children.Add(icon);
            column++;
        }

        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var title = Widgets.Text(entry.Title, 14);
        title.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(title, column);
        row.Children.Add(title);
        if (entry.Detail.Length > 0)
        {
            column++;
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var detail = Widgets.Text(entry.Detail, 12, secondary: true);
            detail.Margin = new Thickness(12, 0, 12, 0);
            detail.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(detail, column);
            row.Children.Add(detail);
        }

        return row;
    }

    private const int ShortcutTargetCacheLimit = 256;
    private static readonly Dictionary<string, string> ShortcutTargets = new(StringComparer.OrdinalIgnoreCase);

    private static Image? IconFor(Entry entry)
    {
        if (entry.IconPath.Length == 0)
        {
            return null;
        }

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

internal static class Glyphs
{
    private static readonly FontFamily Family = new("Segoe Fluent Icons, Segoe MDL2 Assets");

    public static TextBlock? For(string title)
    {
        var glyph = title switch
        {
            "Open" => "\uE8A7",
            "Paste" or "Paste plain" => "\uE77F",
            "Show in File Explorer" => "\uE8B7",
            "Copy path" => "\uE8C8",
            "Give it a key…" => "\uE765",
            "Give it an alias…" => "\uE8AC",
            "Pin" or "Unpin" => "\uE718",
            "Keep as top result" => "\uE734",
            "Keep as snippet" => "\uE70B",
            var s when s.StartsWith("Share", StringComparison.Ordinal) => "\uE72D",
            "Delete" => "\uE74D",
            "Pause capture" or "Resume" => "\uE769",
            "Ignore next copy" => "\uE711",
            "Paste sequence" or "Paste last 5 clips" => "\uE8FD",
            "Settings…" => "\uE713",
            "Quit" => "\uE7E8",
            _ => "",
        };
        if (glyph.Length == 0)
        {
            return null;
        }

        return new TextBlock
        {
            Text = glyph,
            FontFamily = Family,
            FontSize = 14,
            Foreground = title == "Delete" ? Theme.Danger : Theme.Secondary,
            VerticalAlignment = VerticalAlignment.Center,
            Width = 20,
        };
    }
}

internal sealed class ActionMenu
{
    private readonly Popup _popup = new() { IsLightDismissEnabled = true };
    private readonly TextBox _query = new();
    private readonly StackPanel _rows = new();
    private readonly TextBlock _liveStatus;
    private IReadOnlyList<RowAction> _actions = [];
    private int _selected;

    public ActionMenu()
    {
        _query.PlaceholderText = "Search actions";
        _query.FontFamily = Theme.Sans;
        _query.FontSize = TypeScale.Input;
        _query.Height = 36;
        _query.BorderThickness = new Thickness(0);
        _query.UseSystemFocusVisuals = true;
        _query.Background = Theme.Transparent;
        _query.Padding = new Thickness(Space.Lg, 0, Space.Lg, 0);
        AutomationProperties.SetName(_query, "Search actions");
        _query.TextChanged += (_, _) => Paint();
        _query.PreviewKeyDown += (_, args) => args.Handled = Handle(args.Key);
        _liveStatus = new TextBlock { Opacity = 0, Height = 0, Width = 0, IsHitTestVisible = false };
        AutomationProperties.SetLiveSetting(_liveStatus, AutomationLiveSetting.Polite);
        var panel = new StackPanel { Width = Metrics.ActionWidth };
        panel.Children.Add(_query);
        panel.Children.Add(_rows);
        panel.Children.Add(_liveStatus);
        _popup.Child = new Border
        {
            Background = Theme.Panel,
            CornerRadius = new CornerRadius(Radius.Lg),
            BorderBrush = Theme.Rule,
            BorderThickness = new Thickness(1),
            Child = panel,
        };
    }

    public Popup Popup => _popup;

    public bool IsOpen => _popup.IsOpen;

    public void Show(FrameworkElement anchor, IReadOnlyList<RowAction> actions)
    {
        _actions = actions;
        _query.Text = "";
        _selected = 0;
        Paint();
        _popup.PlacementTarget = anchor;
        _popup.HorizontalOffset = Math.Max(Space.Md, anchor.ActualWidth - Metrics.ActionWidth - Space.Md);
        _popup.VerticalOffset = anchor.ActualHeight;
        _popup.IsOpen = true;
        _query.Focus(FocusState.Programmatic);
    }

    public void Hide() => _popup.IsOpen = false;

    public bool Handle(VirtualKey key)
    {
        if (!_popup.IsOpen)
        {
            return false;
        }

        if (key == VirtualKey.Escape || (key == VirtualKey.K && KeyState.Control()))
        {
            Hide();
            return true;
        }

        var shown = Shown();
        if (key == VirtualKey.Down)
        {
            _selected = shown.Count == 0 ? 0 : Math.Min(shown.Count - 1, _selected + 1);
            Paint();
            return true;
        }

        if (key == VirtualKey.Up)
        {
            _selected = Math.Max(0, _selected - 1);
            Paint();
            return true;
        }

        if (key == VirtualKey.Enter && _selected >= 0 && _selected < shown.Count)
        {
            var action = shown[_selected];
            Hide();
            action.Run();
            return true;
        }

        return false;
    }

    private void Paint()
    {
        var shown = Shown();
        if (_selected >= shown.Count)
        {
            _selected = Math.Max(0, shown.Count - 1);
        }

        _rows.Children.Clear();
        for (var index = 0; index < shown.Count; index++)
        {
            var action = shown[index];
            if (action.Danger)
            {
                _rows.Children.Add(new Border { Height = 1, Margin = new Thickness(12, 4, 12, 4), Background = Theme.Rule });
            }

            var isSelected = index == _selected;
            var row = new Grid { Height = Metrics.ActionRowHeight, Background = isSelected ? Theme.Selection : Theme.Transparent, Padding = new Thickness(Space.Lg, 0, Space.Lg, 0) };
            AutomationProperties.SetName(row, action.Accelerator.Length > 0 ? $"{action.Title}, {action.Accelerator}" : action.Title);
            AutomationProperties.SetItemStatus(row, isSelected ? "Selected" : "");
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Space.Xxxl) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var glyph = Glyphs.For(action.Title);
            if (glyph is not null)
            {
                glyph.VerticalAlignment = VerticalAlignment.Center;
                row.Children.Add(glyph);
            }

            var title = Widgets.Text(action.Title, 14);
            title.Foreground = action.Danger ? Theme.Danger : Theme.Ink;
            title.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(title, 1);
            row.Children.Add(title);
            if (action.Accelerator.Length > 0)
            {
                var hint = Widgets.Text(action.Accelerator, 12, secondary: true);
                hint.VerticalAlignment = VerticalAlignment.Center;
                Grid.SetColumn(hint, 2);
                row.Children.Add(hint);
            }

            var captured = index;
            row.PointerPressed += (_, args) =>
            {
                _selected = captured;
                var chosen = shown[captured];
                Hide();
                chosen.Run();
                args.Handled = true;
            };
            _rows.Children.Add(row);
        }

        if (_selected >= 0 && _selected < shown.Count)
        {
            var current = shown[_selected];
            _liveStatus.Text = current.Accelerator.Length > 0 ? $"{current.Title}, {current.Accelerator}" : current.Title;
            FrameworkElementAutomationPeer.FromElement(_liveStatus)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }
    }

    private List<RowAction> Shown()
    {
        var query = _query.Text.Trim();
        if (query.Length == 0)
        {
            return _actions.ToList();
        }

        return _actions.Where(action => action.Title.Contains(query, StringComparison.OrdinalIgnoreCase)).ToList();
    }
}
