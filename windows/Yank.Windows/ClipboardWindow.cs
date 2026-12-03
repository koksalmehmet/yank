// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace Yank.Windows;

internal sealed class ClipboardWindow
{
    private const double LockedHeight = 220;
    private static readonly IReadOnlyDictionary<string, UsageRecord> NoUsage = new Dictionary<string, UsageRecord>();

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly ResultList _results = new();
    private readonly ActionMenu _actions = new();
    private readonly ScrollViewer _resultsScroll;
    private readonly StackPanel _lockPanel;
    private readonly TextBlock _lockError;
    private readonly Button _unlockButton;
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
        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var layer = new Grid();
        _resultsScroll = new ScrollViewer { Content = _results };
        _resultsScroll.ViewChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _resultsScroll.SizeChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _results.ScrollTo += offset => _resultsScroll.ChangeView(null, offset, null, true);
        _lockError = new TextBlock
        {
            FontFamily = Theme.Sans,
            FontSize = 12,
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
            Spacing = 12,
            Padding = new Thickness(24),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        var lockTitle = Widgets.Text("Yank is locked", 15, semibold: true);
        lockTitle.HorizontalAlignment = HorizontalAlignment.Center;
        _lockPanel.Children.Add(lockTitle);
        _lockPanel.Children.Add(_lockError);
        _lockPanel.Children.Add(_unlockButton);
        layer.Children.Add(_resultsScroll);
        layer.Children.Add(_lockPanel);
        layer.Children.Add(_actions.Popup);
        root.Children.Add(layer);
        var footer = Footer();
        Grid.SetRow(footer, 1);
        root.Children.Add(footer);
        _frame = new ContentControl
        {
            Background = Theme.Transparent,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Content = root,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
        };
        _frame.PreviewKeyDown += (_, args) => OnKey(args);
        _window.Content = _frame;
        _height = new Spring(Metrics.RowHeight + Metrics.FooterHeight);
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
        UpdateLockVisuals(scrollToSelection: true);
        var contentHeight = _host.Lock.IsLocked ? LockedHeight : Math.Max(Metrics.RowHeight, _results.ContentHeight);
        var height = Math.Min(Metrics.MaxLauncherHeight, contentHeight + Metrics.FooterHeight);
        var caret = _host.Caret;
        var x = caret.Known ? caret.X - (int)Metrics.CaretGapLeft : caret.X;
        var y = caret.Known ? caret.Y + (int)Metrics.CaretGapBelow : caret.Y;
        Chrome.Place(_window, x, y, Metrics.ClipboardWidth, height);
        _height.MoveTo(height);
        _open = true;
        _shownAt = Environment.TickCount64;
        if (_window.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        _window.Activate();
        _frame.Focus(FocusState.Programmatic);
        if (_host.Lock.IsLocked)
        {
            _ = UnlockFromPanelAsync();
        }
        else
        {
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
        var contentHeight = _host.Lock.IsLocked ? LockedHeight : Math.Max(Metrics.RowHeight, _results.ContentHeight);
        var height = Math.Min(Metrics.MaxLauncherHeight, contentHeight + Metrics.FooterHeight);
        _height.MoveTo(height);
        if (unlockedNow && !_host.Lock.IsLocked)
        {
            AppLock.PlayReveal(_resultsScroll);
        }
    }

    private void UpdateLockVisuals(bool scrollToSelection)
    {
        if (_host.Lock.IsLocked)
        {
            _actions.Hide();
            _results.Set([], scrollToSelection: false);
            _resultsScroll.Visibility = Visibility.Collapsed;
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
            _resultsScroll.Visibility = Visibility.Visible;
            _results.Set(Entries(), scrollToSelection);
        }
    }

    public nint WindowHandle => Chrome.Handle(_window);

    private async Task UnlockFromPanelAsync()
    {
        var unlocked = await _host.Lock.UnlockAsync(WindowHandle, "Unlock Yank to view your clipboard history");
        if (_open)
        {
            _window.Activate();
            _frame.Focus(FocusState.Programmatic);
            if (unlocked)
            {
                Refresh();
            }
        }
    }

    private List<Entry> Entries() => _host.Clips().Select(clip => LauncherSearch.ClipEntry(clip, NoUsage)).ToList();

    private void OnKey(Microsoft.UI.Xaml.Input.KeyRoutedEventArgs args)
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

        if (_key && args.Key is not (VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu))
        {
            args.Handled = true;
            var gesture = HotkeyGesture.FromKey(args.Key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
            _key = false;
            if (gesture is not null && _armed is not null)
            {
                _host.TryBind(_armed, gesture);
            }

            return;
        }

        if (args.Key == VirtualKey.Escape)
        {
            args.Handled = true;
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

        if (args.Key == VirtualKey.Delete && _results.Current is Entry doomed)
        {
            args.Handled = true;
            _host.DeleteEntry(doomed);
            return;
        }

        if (args.Key == VirtualKey.Z && KeyState.Control())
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
        _actions.Show(anchor, _host.Actions(entry, "", () => _host.BeginAlias(entry), () => _key = true));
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
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 12, 0) };
        row.Children.Add(Widgets.Text("Paste", 12, secondary: true));
        row.Children.Add(Widgets.Caps("Enter"));
        row.Children.Add(Widgets.Text("Plain", 12, secondary: true));
        row.Children.Add(Widgets.Caps("Shift+Enter"));
        return new Grid { Height = Metrics.FooterHeight, Children = { row } };
    }
}
