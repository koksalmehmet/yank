// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Windows.Foundation;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Yank.Windows;

internal sealed class ResultList : Grid
{
    private const double RealizeMargin = 480;
    private const double BarInset = 9;
    private const double BarHeight = 14;
    private const double BarWidth = 3;
    private const double HeadingIndent = 16;

    private readonly Grid _layer = new() { VerticalAlignment = VerticalAlignment.Top };
    private readonly Border _bar;
    private readonly TextBlock _liveStatus;
    private readonly Spring _barY;
    private readonly DispatcherTimer _stagger = new() { Interval = TimeSpan.FromSeconds(Motion.FrameSeconds) };
    private readonly List<Entry> _entries = [];
    private readonly List<Item> _items = [];

    private sealed record Item(double Top, double Height, Entry? Entry, string Heading, int Row, string Note = "");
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
            Width = BarWidth,
            Height = BarHeight,
            CornerRadius = new CornerRadius(BarWidth / 2),
            Background = Theme.Amber,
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
        _barY.Changed += value => _bar.Margin = new Thickness(Metrics.PanelInset, value, 0, 0);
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
    }

    /// <summary>Shows the entries under their section headings. A non-empty <paramref name="note"/> is a muted line under a leading "Recent" heading, above the entries.</summary>
    public void Set(IReadOnlyList<Entry> entries, bool scrollToSelection = false, string note = "")
    {
        var identity = note + '\n' + string.Join('\n', entries.Select(entry => entry.Id));
        var animate = Motion.Effects && identity != _identity;
        _identity = identity;
        _entries.Clear();
        _entries.AddRange(entries);
        Reset();
        double y = 0;
        var section = "";
        if (note.Length > 0)
        {
            _items.Add(new Item(y, Metrics.PanelSectionHeight, null, PanelSearch.SectionRecent, -1));
            y += Metrics.PanelSectionHeight;
            _items.Add(new Item(y, Metrics.PanelNoteHeight, null, "", -1, note));
            y += Metrics.PanelNoteHeight;
        }

        foreach (var entry in entries)
        {
            if (entry.Section.Length > 0 && entry.Section != section)
            {
                section = entry.Section;
                _items.Add(new Item(y, Metrics.PanelSectionHeight, null, section, -1));
                y += Metrics.PanelSectionHeight;
            }

            _rowItems.Add(_items.Count);
            _items.Add(new Item(y, Metrics.PanelRowHeight, entry, "", _rowItems.Count - 1));
            y += Metrics.PanelRowHeight;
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
        var height = !_viewport.IsEmpty && _viewport.Height > 0 ? _viewport.Height : Metrics.MaxPanelHeight;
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
        var bottom = hasViewport ? _viewport.Y + _viewport.Height + RealizeMargin : Metrics.MaxPanelHeight + RealizeMargin;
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
            var row = new RowView(entry);
            var rowIndex = item.Row;
            row.SetSelected(rowIndex == _selected);
            row.Margin = new Thickness(Metrics.PanelInset, item.Top, Metrics.PanelInset, 0);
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
            var heading = Widgets.Text(item.Heading, TypeScale.Caption, secondary: true, semibold: true);
            heading.Height = Metrics.PanelSectionHeight;
            heading.VerticalAlignment = VerticalAlignment.Bottom;
            heading.Padding = new Thickness(0, 0, 0, Space.Xs);
            heading.Margin = new Thickness(HeadingIndent, item.Top, Space.Lg, 0);
            AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
            element = heading;
        }
        else if (item.Note.Length > 0)
        {
            var note = Widgets.Text(item.Note, TypeScale.Body, secondary: true);
            note.Height = Metrics.PanelNoteHeight;
            note.Padding = new Thickness(0, Space.Md, 0, 0);
            note.Margin = new Thickness(HeadingIndent, item.Top, Space.Lg, 0);
            element = note;
        }
        else
        {
            throw new InvalidOperationException("A result item is neither a row, a heading nor a note.");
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
            if (_items[index].Row >= 0 && element is RowView row)
            {
                row.SetSelected(_items[index].Row == _selected);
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
    }
}

internal sealed class ActionMenu
{
    private const double SeparatorInset = 8;

    private readonly Popup _popup = new() { IsLightDismissEnabled = true };
    private readonly StackPanel _rows = new() { Padding = new Thickness(Metrics.MenuInset) };
    private readonly TextBlock _liveStatus;
    private IReadOnlyList<RowAction> _actions = [];
    private int _selected;

    public ActionMenu()
    {
        _liveStatus = new TextBlock { Opacity = 0, Height = 0, Width = 0, IsHitTestVisible = false };
        AutomationProperties.SetLiveSetting(_liveStatus, AutomationLiveSetting.Polite);
        var panel = new StackPanel { Width = Metrics.ActionWidth };
        panel.Children.Add(_rows);
        panel.Children.Add(_liveStatus);
        AutomationProperties.SetName(_rows, "Actions");
        _popup.Child = new Border
        {
            Background = Theme.Panel,
            CornerRadius = new CornerRadius(Radius.Md + 1),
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
        _selected = 0;
        Paint();
        _popup.PlacementTarget = anchor;
        _popup.HorizontalOffset = Math.Max(Space.Md, anchor.ActualWidth - Metrics.ActionWidth - Space.Md);
        _popup.VerticalOffset = anchor.ActualHeight;
        _popup.IsOpen = true;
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

        if (key == VirtualKey.Down)
        {
            _selected = Math.Min(_actions.Count - 1, _selected + 1);
            Paint();
            return true;
        }

        if (key == VirtualKey.Up)
        {
            _selected = Math.Max(0, _selected - 1);
            Paint();
            return true;
        }

        if (key == VirtualKey.Enter && _selected >= 0 && _selected < _actions.Count)
        {
            var action = _actions[_selected];
            Hide();
            action.Run();
            return true;
        }

        return false;
    }

    private void Paint()
    {
        _rows.Children.Clear();
        for (var index = 0; index < _actions.Count; index++)
        {
            var action = _actions[index];
            if (action.Danger)
            {
                _rows.Children.Add(new Border { Height = 1, Margin = new Thickness(SeparatorInset, Metrics.MenuInset, SeparatorInset, Metrics.MenuInset), Background = Theme.Rule });
            }

            var isSelected = index == _selected;
            var row = new Grid
            {
                Height = Metrics.ActionRowHeight,
                CornerRadius = new CornerRadius(Metrics.MenuRowRadius),
                Background = isSelected ? Theme.Amber : Theme.Transparent,
                Padding = new Thickness(Space.Md, 0, Space.Md, 0),
            };
            AutomationProperties.SetName(row, action.Accelerator.Length > 0 ? $"{action.Title}, {action.Accelerator}" : action.Title);
            AutomationProperties.SetItemStatus(row, isSelected ? "Selected" : "");
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var title = Widgets.Text(action.Title, TypeScale.Body);
            title.Foreground = isSelected ? Theme.OnAmber : Theme.Ink;
            row.Children.Add(title);
            if (action.Accelerator.Length > 0)
            {
                var hint = Widgets.Text(action.Accelerator, TypeScale.Caption, secondary: true);
                hint.Foreground = isSelected ? Theme.OnAmber : Theme.Secondary;
                Grid.SetColumn(hint, 1);
                row.Children.Add(hint);
            }

            var captured = index;
            row.PointerPressed += (_, args) =>
            {
                var chosen = _actions[captured];
                Hide();
                chosen.Run();
                args.Handled = true;
            };
            _rows.Children.Add(row);
        }

        if (_selected >= 0 && _selected < _actions.Count)
        {
            var current = _actions[_selected];
            _liveStatus.Text = current.Accelerator.Length > 0 ? $"{current.Title}, {current.Accelerator}" : current.Title;
            FrameworkElementAutomationPeer.FromElement(_liveStatus)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }
    }
}
