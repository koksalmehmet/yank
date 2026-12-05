// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Yank.Windows;

internal sealed class ClipboardWindow
{
    private const double LockedHeight = 220;
    private const double EmptyHeight = 148;
    private const double FilterHeight = 44;
    private static readonly IReadOnlyDictionary<string, UsageRecord> NoUsage = new Dictionary<string, UsageRecord>();

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBox _filter = new();
    private readonly Border _filterBar;
    private readonly Border _modeBanner;
    private readonly TextBlock _modeBannerText;
    private readonly ResultList _results = new();
    private readonly ActionMenu _actions = new();
    private readonly ScrollViewer _resultsScroll;
    private readonly StackPanel _emptyPanel;
    private readonly TextBlock _emptyTitle;
    private readonly TextBlock _emptyDetail;
    private readonly StackPanel _lockPanel;
    private readonly TextBlock _lockError;
    private readonly Button _unlockButton;
    private readonly Grid _footer;
    private readonly ContentControl _frame;
    private readonly Spring _height;
    private bool _open;
    private bool _key;
    private Entry? _armed;
    private long _shownAt;
    private int _lastUnlockSequence;

    public ClipboardWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Clipboard);
        _results.RowInvoked += () => PasteCurrent(plain: false);

        _filter.PlaceholderText = "Filter clips";
        _filter.FontFamily = Theme.Sans;
        _filter.FontSize = TypeScale.Body;
        _filter.BorderThickness = new Thickness(0);
        _filter.UseSystemFocusVisuals = true;
        _filter.Background = Theme.Transparent;
        _filter.Padding = new Thickness(Space.Lg, Space.Md, Space.Lg, Space.Md);
        _filter.VerticalAlignment = VerticalAlignment.Center;
        AutomationProperties.SetName(_filter, "Filter clips");
        _filter.TextChanged += (_, _) => ApplyFilter(scrollToSelection: true);
        _filter.PreviewKeyDown += (_, args) => OnKey(args);

        _filterBar = new Border
        {
            Height = FilterHeight,
            BorderBrush = Theme.Rule,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = _filter,
        };

        _modeBannerText = Widgets.Text("", TypeScale.Control, semibold: true);
        _modeBannerText.Foreground = Theme.OnAmber;
        _modeBanner = new Border
        {
            Background = Theme.Amber,
            Padding = new Thickness(Space.Lg, Space.Xs, Space.Lg, Space.Xs),
            Child = _modeBannerText,
            Visibility = Visibility.Collapsed,
        };

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var layer = new Grid();
        _resultsScroll = new ScrollViewer { Content = _results };
        _resultsScroll.ViewChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _resultsScroll.SizeChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _results.ScrollTo += offset => _resultsScroll.ChangeView(null, offset, null, true);

        _emptyTitle = Widgets.Text("No clips yet", TypeScale.Title, semibold: true);
        _emptyTitle.HorizontalAlignment = HorizontalAlignment.Center;
        _emptyDetail = Widgets.Text("Copy anything to see it here.", TypeScale.Control, secondary: true);
        _emptyDetail.HorizontalAlignment = HorizontalAlignment.Center;
        _emptyDetail.TextWrapping = TextWrapping.Wrap;
        _emptyPanel = new StackPanel
        {
            Spacing = Space.Xs,
            Padding = new Thickness(Space.Xxxl),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        _emptyPanel.Children.Add(_emptyTitle);
        _emptyPanel.Children.Add(_emptyDetail);

        _lockError = new TextBlock
        {
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Control,
            Foreground = Theme.Danger,
            TextWrapping = TextWrapping.Wrap,
            HorizontalAlignment = HorizontalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        _unlockButton = Widgets.Primary("Unlock");
        _unlockButton.HorizontalAlignment = HorizontalAlignment.Center;
        _unlockButton.Click += (_, _) => _ = UnlockFromPanelAsync();
        _lockPanel = new StackPanel
        {
            Spacing = Space.Lg,
            Padding = new Thickness(Space.Xxxl),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        var lockTitle = Widgets.Text("Yank is locked", TypeScale.Title, semibold: true);
        lockTitle.HorizontalAlignment = HorizontalAlignment.Center;
        _lockPanel.Children.Add(lockTitle);
        _lockPanel.Children.Add(_lockError);
        _lockPanel.Children.Add(_unlockButton);

        layer.Children.Add(_resultsScroll);
        layer.Children.Add(_emptyPanel);
        layer.Children.Add(_lockPanel);
        layer.Children.Add(_actions.Popup);

        root.Children.Add(_filterBar);
        Grid.SetRow(_modeBanner, 1);
        root.Children.Add(_modeBanner);
        Grid.SetRow(layer, 2);
        root.Children.Add(layer);
        _footer = Footer();
        Grid.SetRow(_footer, 3);
        root.Children.Add(_footer);

        _frame = new ContentControl
        {
            Background = Theme.Panel,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Content = root,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        _frame.PreviewKeyDown += (_, args) => OnKey(args);
        _window.Content = _frame;
        _height = new Spring(FilterHeight + EmptyHeight);
        _height.Changed += value =>
        {
            if (_open)
            {
                Chrome.ResizeHeight(_window, value);
            }
        };
        _window.Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated
                && _open
                && !_host.Lock.IsAuthenticating
                && Environment.TickCount64 - _shownAt >= Metrics.DeactivateGraceMilliseconds)
            {
                Hide();
            }
        };
        _window.AppWindow.Closing += (_, args) =>
        {
            if (!_host.Quitting)
            {
                args.Cancel = true;
                Hide();
            }
        };
    }

    public Window Window => _window;
    public bool IsOpen => _open;

    public void Show()
    {
        _lastUnlockSequence = _host.Lock.UnlockSequence;
        SetKeyMode(false);
        _filter.Text = "";
        UpdateLockVisuals(scrollToSelection: true);
        var height = DesiredHeight();
        var caret = _host.Caret;
        var x = caret.Known ? caret.X - (int)Metrics.CaretGapLeft : caret.X;
        var y = caret.Known ? caret.Y + (int)Metrics.CaretGapBelow : caret.Y;
        Chrome.Place(_window, x, y, Metrics.ClipboardWidth, height);
        _height.MoveTo(height);
        _open = true;
        _shownAt = Environment.TickCount64;
        _frame.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        _window.Activate();
        if (_host.Lock.IsLocked)
        {
            _frame.Focus(FocusState.Programmatic);
            _ = UnlockFromPanelAsync();
        }
        else
        {
            _filter.Focus(FocusState.Programmatic);
            _host.Lock.RecordActivity();
        }
    }

    public void Hide()
    {
        if (!_open)
        {
            return;
        }

        _open = false;
        SetKeyMode(false);
        _actions.Hide();
        _window.AppWindow.Hide();
        _host.Lock.LockIfImmediate();
    }

    public void Refresh()
    {
        if (!_open)
        {
            return;
        }

        var unlockedNow = _host.Lock.UnlockSequence != _lastUnlockSequence;
        _lastUnlockSequence = _host.Lock.UnlockSequence;
        UpdateLockVisuals(unlockedNow);
        _height.MoveTo(DesiredHeight());
        if (unlockedNow && !_host.Lock.IsLocked)
        {
            AppLock.PlayReveal(_resultsScroll);
            _filter.Focus(FocusState.Programmatic);
        }
    }

    private double DesiredHeight()
    {
        if (_host.Lock.IsLocked)
        {
            return LockedHeight;
        }

        var bannerHeight = _modeBanner.Visibility == Visibility.Visible ? 28 : 0;
        var footerHeight = _footer.Visibility == Visibility.Visible ? Metrics.FooterHeight : 0;
        var contentHeight = _results.Count == 0 ? EmptyHeight : Math.Max(Metrics.RowHeight, _results.ContentHeight);
        return Math.Min(Metrics.MaxLauncherHeight, FilterHeight + bannerHeight + contentHeight + footerHeight);
    }

    private void UpdateLockVisuals(bool scrollToSelection)
    {
        if (_host.Lock.IsLocked)
        {
            _actions.Hide();
            SetKeyMode(false);
            _results.Set([], scrollToSelection: false);
            _filterBar.Visibility = Visibility.Collapsed;
            _resultsScroll.Visibility = Visibility.Collapsed;
            _emptyPanel.Visibility = Visibility.Collapsed;
            _footer.Visibility = Visibility.Collapsed;
            _lockPanel.Visibility = Visibility.Visible;
            _unlockButton.Content = _host.Lock.IsAuthenticating ? "Unlocking…" : "Unlock";
            _unlockButton.IsEnabled = !_host.Lock.IsAuthenticating;
            if (_host.Lock.ErrorMessage is string error && error.Length > 0)
            {
                _lockError.Text = error;
                _lockError.Visibility = Visibility.Visible;
            }
            else
            {
                _lockError.Visibility = Visibility.Collapsed;
            }
        }
        else
        {
            _lockPanel.Visibility = Visibility.Collapsed;
            _filterBar.Visibility = Visibility.Visible;
            ApplyFilter(scrollToSelection);
        }
    }

    private void ApplyFilter(bool scrollToSelection)
    {
        if (_host.Lock.IsLocked)
        {
            return;
        }

        var query = _filter.Text.Trim();
        var entries = Entries(query);
        _results.Set(entries, scrollToSelection);
        if (entries.Count == 0)
        {
            _resultsScroll.Visibility = Visibility.Collapsed;
            _emptyPanel.Visibility = Visibility.Visible;
            _footer.Visibility = Visibility.Collapsed;
            if (query.Length == 0)
            {
                _emptyTitle.Text = "No clips yet";
                _emptyDetail.Text = "Copy anything to see it here.";
            }
            else
            {
                _emptyTitle.Text = "No matching clips";
                _emptyDetail.Text = $"No clips match “{query}”.";
            }
        }
        else
        {
            _emptyPanel.Visibility = Visibility.Collapsed;
            _resultsScroll.Visibility = Visibility.Visible;
            _footer.Visibility = Visibility.Visible;
        }

        if (_open)
        {
            _height.MoveTo(DesiredHeight());
        }
    }

    public nint WindowHandle => Chrome.Handle(_window);

    private async Task UnlockFromPanelAsync()
    {
        var unlocked = await _host.Lock.UnlockAsync(WindowHandle, "Unlock Yank to view your clipboard history");
        if (_open)
        {
            _window.Activate();
            if (unlocked)
            {
                Refresh();
            }
            else
            {
                _frame.Focus(FocusState.Programmatic);
            }
        }
    }

    private List<Entry> Entries(string query)
    {
        var clips = _host.Clips();
        if (query.Length == 0)
        {
            return clips.Select(clip => LauncherSearch.ClipEntry(clip, NoUsage)).ToList();
        }

        return clips
            .Where(clip => MatchesClip(clip, query))
            .Select(clip => LauncherSearch.ClipEntry(clip, NoUsage))
            .ToList();
    }

    private static bool MatchesClip(ClipSummary clip, string query)
    {
        if (clip.Title.Contains(query, StringComparison.OrdinalIgnoreCase)
            || clip.Body.Contains(query, StringComparison.OrdinalIgnoreCase)
            || clip.SourceApp.Contains(query, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (clip.SearchIndex is string searchIndex && searchIndex.Contains(query, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        return clip.Kind == "image" && "image".Contains(query, StringComparison.OrdinalIgnoreCase);
    }

    private void SetKeyMode(bool active)
    {
        _key = active;
        _filter.IsEnabled = !active;
        if (active)
        {
            _modeBannerText.Text = "Press a shortcut key · Esc to cancel";
            _modeBanner.Visibility = Visibility.Visible;
            _frame.Focus(FocusState.Programmatic);
        }
        else
        {
            _modeBanner.Visibility = Visibility.Collapsed;
        }

        if (_open)
        {
            _height.MoveTo(DesiredHeight());
        }
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        if (_host.Lock.IsLocked)
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                Hide();
            }
            else if (args.Key == VirtualKey.Enter)
            {
                args.Handled = true;
                _ = UnlockFromPanelAsync();
            }

            return;
        }

        _host.Lock.RecordActivity();
        if (_actions.IsOpen && _actions.Handle(args.Key))
        {
            args.Handled = true;
            return;
        }

        if (_key)
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                SetKeyMode(false);
                _filter.Focus(FocusState.Programmatic);
                return;
            }

            if (args.Key is not (VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows))
            {
                args.Handled = true;
                var gesture = HotkeyGesture.FromKey(args.Key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
                SetKeyMode(false);
                if (gesture is not null && _armed is not null)
                {
                    _host.TryBind(_armed, gesture);
                }

                _filter.Focus(FocusState.Programmatic);
            }

            return;
        }

        if (args.Key == VirtualKey.Escape)
        {
            args.Handled = true;
            if (_filter.Text.Length > 0)
            {
                _filter.Text = "";
                return;
            }

            Hide();
            return;
        }

        if (args.Key == VirtualKey.Down)
        {
            args.Handled = true;
            _results.Move(1);
            return;
        }

        if (args.Key == VirtualKey.Up)
        {
            args.Handled = true;
            _results.Move(-1);
            return;
        }

        if (args.Key == VirtualKey.Enter)
        {
            args.Handled = true;
            PasteCurrent(KeyState.Shift());
            return;
        }

        if (args.Key == VirtualKey.K && KeyState.Control())
        {
            args.Handled = true;
            OpenActions();
            return;
        }

        var textFocused = _filter.FocusState != FocusState.Unfocused
            || (_window.Content?.XamlRoot is XamlRoot xamlRoot
                && FocusManager.GetFocusedElement(xamlRoot) is TextBox or PasswordBox);
        if (args.Key == VirtualKey.Delete && (KeyState.Shift() || (KeyState.Control() && !textFocused)) && _results.Current is Entry doomed)
        {
            args.Handled = true;
            _host.DeleteEntry(doomed);
            return;
        }

        if (args.Key == VirtualKey.Z && KeyState.Control() && _host.HasPendingUndo)
        {
            args.Handled = true;
            _host.Undo();
            return;
        }

        if (KeyState.Control() && Digit(args.Key) is int digit)
        {
            args.Handled = true;
            var index = digit - 1;
            if (index >= 0 && index < _results.Count)
            {
                _results.Select(index);
                PasteCurrent(plain: false);
            }
        }
    }

    private void PasteCurrent(bool plain)
    {
        if (_results.Current is Entry entry)
        {
            _host.Activate(entry, reveal: false, plain: plain);
        }
    }

    private void OpenActions()
    {
        if (_results.Current is not Entry entry || _results.CurrentElement is not FrameworkElement anchor)
        {
            return;
        }

        _armed = entry;
        _actions.Show(anchor, _host.Actions(entry, _filter.Text, () => _host.BeginAlias(entry), () => SetKeyMode(true)));
    }

    private static int? Digit(VirtualKey key)
    {
        if (key is >= VirtualKey.Number1 and <= VirtualKey.Number9)
        {
            return key - VirtualKey.Number1 + 1;
        }

        if (key is >= VirtualKey.NumberPad1 and <= VirtualKey.NumberPad9)
        {
            return key - VirtualKey.NumberPad1 + 1;
        }

        return null;
    }

    private static Grid Footer()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(Space.Lg, 0, Space.Lg, 0) };
        row.Children.Add(Widgets.Text("Paste", TypeScale.Control, secondary: true));
        row.Children.Add(Widgets.Caps("Enter"));
        row.Children.Add(Widgets.Text("Plain", TypeScale.Control, secondary: true));
        row.Children.Add(Widgets.Caps("Shift+Enter"));
        return new Grid { Height = Metrics.FooterHeight, Children = { row } };
    }
}
