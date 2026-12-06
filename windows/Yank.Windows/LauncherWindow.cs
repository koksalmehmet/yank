// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.System;

namespace Yank.Windows;

internal sealed class LauncherWindow
{
    private const double OpenScale = 0.98;
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBox _query = new();
    private readonly Button _unfoldButton;
    private readonly Border _modeBanner;
    private readonly TextBlock _modeBannerText;
    private readonly ResultList _results = new();
    private readonly Grid _body;
    private readonly Grid _footer;
    private readonly TextBlock _primaryVerbText;
    private readonly ActionMenu _actions = new();
    private readonly ScaleTransform _scale = new() { ScaleX = 1, ScaleY = 1 };
    private readonly Spring _height;
    private DispatcherTimer? _fade;
    private bool _open;
    private bool _folded = true;
    private bool _alias;
    private bool _key;
    private string _savedQueryBeforeKey = "";
    private Entry? _armed;
    private long _shownAt;
    private int _lastUnlockSequence;

    public LauncherWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Launcher);
        _query.FontFamily = Theme.Sans;
        _query.FontSize = TypeScale.Stat;
        _query.BorderThickness = new Thickness(0);
        _query.UseSystemFocusVisuals = true;
        _query.Background = Theme.Transparent;
        _query.Padding = new Thickness(0, 0, Space.Md, 0);
        _query.VerticalAlignment = VerticalAlignment.Center;
        _query.PlaceholderText = "Search apps, files, clips…";
        AutomationProperties.SetName(_query, "Search");
        _query.TextChanged += (_, _) => OnText();
        _query.PreviewKeyDown += (_, args) => OnKey(args);
        _query.PointerPressed += (_, _) =>
        {
            if (_folded)
            {
                Unfold();
            }
        };

        _unfoldButton = new Button
        {
            Content = new TextBlock
            {
                Text = "\uE70D",
                FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
                FontSize = TypeScale.Control,
                Foreground = Theme.Secondary,
            },
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            Width = 32,
            Height = 32,
            Padding = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        AutomationProperties.SetName(_unfoldButton, "Show suggestions");
        _unfoldButton.Click += (_, _) =>
        {
            if (_folded)
            {
                Unfold();
            }
            else
            {
                Fold();
            }
        };

        var field = new Grid { Height = Metrics.FieldHeight };
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(40) });
        var brand = Widgets.Brand(20);
        brand.HorizontalAlignment = HorizontalAlignment.Center;
        brand.VerticalAlignment = VerticalAlignment.Center;
        field.Children.Add(brand);
        Grid.SetColumn(_query, 1);
        field.Children.Add(_query);
        Grid.SetColumn(_unfoldButton, 2);
        field.Children.Add(_unfoldButton);

        _modeBannerText = Widgets.Text("", TypeScale.Control, semibold: true);
        _modeBannerText.Foreground = Theme.OnAmber;
        _modeBanner = new Border
        {
            Background = Theme.Amber,
            Padding = new Thickness(Space.Xl, Space.Xs, Space.Xl, Space.Xs),
            Child = _modeBannerText,
            Visibility = Visibility.Collapsed,
        };

        _results.RowInvoked += ActivateCurrent;
        _results.SelectionChanged += UpdatePrimaryVerb;
        var scroll = new ScrollViewer { Content = _results, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        scroll.ViewChanged += (_, _) => _results.NoteVisible(scroll.VerticalOffset, scroll.ViewportHeight);
        scroll.SizeChanged += (_, _) => _results.NoteVisible(scroll.VerticalOffset, scroll.ViewportHeight);
        _results.ScrollTo += offset => scroll.ChangeView(null, offset, null, true);
        _body = new Grid();
        _body.Children.Add(scroll);
        _body.Children.Add(_actions.Popup);
        _footer = Footer(out _primaryVerbText);
        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.Children.Add(field);
        Grid.SetRow(_modeBanner, 1);
        root.Children.Add(_modeBanner);
        Grid.SetRow(_body, 2);
        root.Children.Add(_body);
        Grid.SetRow(_footer, 3);
        root.Children.Add(_footer);
        root.RenderTransform = _scale;
        root.RenderTransformOrigin = new Point(0.5, 0);
        _window.Content = new Border
        {
            Background = Theme.Panel,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Child = root,
        };
        _height = new Spring(Metrics.FieldHeight);
        _height.Changed += value =>
        {
            if (_open)
            {
                Chrome.ResizeHeight(_window, value);
            }
        };
        _body.Visibility = Visibility.Collapsed;
        _footer.Visibility = Visibility.Collapsed;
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
        Theme.Changed += ApplyTheme;
    }

    public Window Window => _window;
    public nint WindowHandle => Chrome.Handle(_window);

    public bool IsOpen => _open;

    public void Show()
    {
        _folded = true;
        _alias = false;
        _key = false;
        _savedQueryBeforeKey = "";
        _armed = null;
        _results.Clear();
        _query.Text = "";
        _query.PlaceholderText = DefaultPlaceholder();
        _modeBanner.Visibility = Visibility.Collapsed;
        _unfoldButton.Visibility = Visibility.Visible;
        _body.Visibility = Visibility.Collapsed;
        _footer.Visibility = Visibility.Collapsed;
        _actions.Hide();
        _height.MoveTo(Metrics.FieldHeight);
        Chrome.PlaceCentered(_window, Metrics.LauncherWidth, Metrics.FieldHeight, Metrics.LauncherTopFraction);
        var pending = _host.TakeAlias();
        if (pending is not null)
        {
            _armed = pending;
            StartAlias();
        }

        _open = true;
        _shownAt = Environment.TickCount64;
        _lastUnlockSequence = _host.Lock.UnlockSequence;
        ApplyTheme();
        _window.Activate();
        _query.Focus(FocusState.Programmatic);
        Fade(true, null);
    }

    public void Hide()
    {
        if (!_open)
        {
            return;
        }

        _open = false;
        _armed = null;
        _results.Clear();
        _actions.Hide();
        Fade(false, () => _window.AppWindow.Hide());
        _host.Lock.LockIfImmediate();
        _host.LauncherClosed();
    }

    public void Refresh()
    {
        if (!_folded)
        {
            var unlockedNow = _host.Lock.UnlockSequence != _lastUnlockSequence;
            _lastUnlockSequence = _host.Lock.UnlockSequence;
            _results.Set(_host.Search(_query.Text));
            Fit();
            if (unlockedNow && !_host.Lock.IsLocked)
            {
                AppLock.PlayReveal(_results);
            }
        }
    }

    private void OnText()
    {
        if (_alias || _key)
        {
            return;
        }

        if (_folded && _query.Text.Length > 0)
        {
            Unfold();
        }

        if (!_folded)
        {
            _results.Set(_host.Search(_query.Text), scrollToSelection: true);
            Fit();
        }
    }

    private void Unfold()
    {
        _folded = false;
        _unfoldButton.Visibility = Visibility.Collapsed;
        _body.Visibility = Visibility.Visible;
        _footer.Visibility = Visibility.Visible;
        _results.Set(_host.Search(_query.Text), scrollToSelection: true);
        Fit();
    }

    private void Fold()
    {
        _folded = true;
        _unfoldButton.Visibility = Visibility.Visible;
        _actions.Hide();
        _body.Visibility = Visibility.Collapsed;
        _footer.Visibility = Visibility.Collapsed;
        _height.MoveTo(Metrics.FieldHeight + (_modeBanner.Visibility == Visibility.Visible ? 28 : 0));
    }

    private void Fit()
    {
        var bannerHeight = _modeBanner.Visibility == Visibility.Visible ? 28 : 0;
        var height = Metrics.FieldHeight + bannerHeight + Math.Min(_results.ContentHeight, Metrics.MaxLauncherHeight - Metrics.FieldHeight - bannerHeight - Metrics.FooterHeight) + Metrics.FooterHeight;
        _height.MoveTo(Math.Min(Metrics.MaxLauncherHeight, height));
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        if (_actions.IsOpen && _actions.Handle(args.Key))
        {
            args.Handled = true;
            return;
        }

        var key = args.Key;
        if (_key)
        {
            if (key == VirtualKey.Escape)
            {
                args.Handled = true;
                ExitSpecialMode();
                return;
            }

            if (key is not (VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows))
            {
                args.Handled = true;
                var gesture = HotkeyGesture.FromKey(key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
                ExitSpecialMode();
                if (gesture is not null && _armed is not null)
                {
                    _host.TryBind(_armed, gesture);
                }
            }

            return;
        }

        if (key == VirtualKey.Escape)
        {
            args.Handled = true;
            Escape();
            return;
        }

        if (key == VirtualKey.Down)
        {
            args.Handled = true;
            if (_folded)
            {
                Unfold();
            }
            else
            {
                _results.Move(1);
            }

            return;
        }

        if (key == VirtualKey.Up && !_folded)
        {
            args.Handled = true;
            _results.Move(-1);
            return;
        }

        if (key == VirtualKey.Enter)
        {
            args.Handled = true;
            if (_alias && _armed is not null)
            {
                _host.SetAlias(_query.Text, _armed.Id);
                ExitSpecialMode();
                _query.Text = "";
                return;
            }

            if (_folded)
            {
                return;
            }

            if (KeyState.Control())
            {
                Invoke(reveal: true, plain: false);
            }
            else
            {
                Invoke(reveal: false, plain: KeyState.Shift());
            }

            return;
        }

        if (key == VirtualKey.K && KeyState.Control())
        {
            args.Handled = true;
            OpenActions();
            return;
        }

        if (key == VirtualKey.P && KeyState.Control() && KeyState.Shift())
        {
            args.Handled = true;
            if (!_folded && _results.Current is Entry current)
            {
                _host.TogglePin(current);
            }

            return;
        }

        if (key == VirtualKey.C && KeyState.Control() && KeyState.Shift())
        {
            args.Handled = true;
            if (!_folded)
            {
                CopyCurrentPath();
            }

            return;
        }

        var textFocused = _query.FocusState != FocusState.Unfocused
            || (_window.Content?.XamlRoot is XamlRoot xamlRoot
                && FocusManager.GetFocusedElement(xamlRoot) is TextBox or PasswordBox);
        if (key == VirtualKey.Delete && (KeyState.Shift() || (KeyState.Control() && !textFocused)) && !_folded && _results.Current is Entry doomed)
        {
            args.Handled = true;
            _host.DeleteEntry(doomed);
            return;
        }

        if (key == VirtualKey.Z && KeyState.Control() && _host.HasPendingUndo)
        {
            args.Handled = true;
            _host.Undo();
        }
    }

    private void Escape()
    {
        if (_alias || _key)
        {
            ExitSpecialMode();
            return;
        }

        if (_query.Text.Length > 0 && _query.SelectionLength != _query.Text.Length)
        {
            _query.SelectAll();
            return;
        }

        if (_query.Text.Length > 0)
        {
            _query.Text = "";
            return;
        }

        if (!_folded)
        {
            Fold();
            return;
        }

        Hide();
    }

    private void OpenActions()
    {
        if (_folded)
        {
            Unfold();
        }

        if (_results.Current is not Entry entry || _results.CurrentElement is not FrameworkElement anchor)
        {
            return;
        }

        _armed = entry;
        _actions.Show(anchor, _host.Actions(entry, _query.Text, StartAlias, StartKey));
    }

    private string DefaultPlaceholder() => _host.FilesOnly ? "Search files" : "Search apps, files, clips…";

    private void StartAlias()
    {
        _alias = true;
        _key = false;
        _query.Text = "";
        _query.PlaceholderText = "Type alias and press Enter";
        _modeBannerText.Text = _armed is null ? "Alias · Enter to save · Esc to cancel" : $"Alias for {_armed.Title} · Enter to save · Esc to cancel";
        _modeBanner.Visibility = Visibility.Visible;
        if (_open)
        {
            Fit();
        }

        _query.Focus(FocusState.Programmatic);
    }

    private void StartKey()
    {
        _key = true;
        _alias = false;
        _savedQueryBeforeKey = _query.Text;
        _query.Text = "";
        _query.PlaceholderText = "Press a shortcut key";
        _modeBannerText.Text = "Press a shortcut key · Esc to cancel";
        _modeBanner.Visibility = Visibility.Visible;
        if (_open)
        {
            Fit();
        }

        _query.Focus(FocusState.Programmatic);
    }

    private void ExitSpecialMode()
    {
        var wasKey = _key;
        _alias = false;
        _key = false;
        _modeBanner.Visibility = Visibility.Collapsed;
        _query.PlaceholderText = DefaultPlaceholder();
        if (wasKey && _savedQueryBeforeKey.Length > 0)
        {
            var restore = _savedQueryBeforeKey;
            _savedQueryBeforeKey = "";
            _query.Text = restore;
        }

        if (_open)
        {
            if (_folded)
            {
                _height.MoveTo(Metrics.FieldHeight);
            }
            else
            {
                Fit();
            }
        }
    }

    private void UpdatePrimaryVerb(Entry? entry)
    {
        _primaryVerbText.Text = entry?.Kind switch
        {
            EntryKind.Clip or EntryKind.Snippet or EntryKind.Emoji or EntryKind.Calculation => "Paste",
            EntryKind.Command => "Run",
            EntryKind.Web => "Search",
            _ => "Open",
        };
    }

    private void ActivateCurrent() => Invoke(reveal: false, plain: false);

    private void Invoke(bool reveal, bool plain)
    {
        if (!_folded && _results.Current is Entry entry)
        {
            _host.Activate(entry, reveal, plain);
        }
    }

    private void CopyCurrentPath()
    {
        if (_folded || _results.Current is not Entry entry)
        {
            return;
        }

        var path = entry.Kind == EntryKind.File ? entry.Payload : entry.IconPath;
        if (path.Length > 0)
        {
            _host.CopyText(path, false);
            _host.ShowHud("Path copied.", undo: false);
        }
    }

    private void Fade(bool open, Action? done)
    {
        _fade?.Stop();
        _fade = null;
        if (!Motion.Effects)
        {
            _scale.ScaleX = 1;
            _scale.ScaleY = 1;
            if (_window.Content is UIElement root)
            {
                root.Opacity = open ? 1 : 0;
            }

            done?.Invoke();
            return;
        }

        var started = Environment.TickCount64;
        var duration = open ? Motion.OpenMilliseconds : Motion.CloseMilliseconds;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(Motion.FrameSeconds) };
        _fade = timer;
        timer.Tick += (_, _) =>
        {
            if (!ReferenceEquals(_fade, timer))
            {
                timer.Stop();
                return;
            }

            var t = Math.Clamp((Environment.TickCount64 - started) / (double)duration, 0, 1);
            if (_window.Content is UIElement root)
            {
                root.Opacity = open ? t : 1 - t;
            }

            var scale = open ? OpenScale + (1 - OpenScale) * t : 1 - (1 - OpenScale) * t;
            _scale.ScaleX = scale;
            _scale.ScaleY = scale;
            if (t >= 1)
            {
                timer.Stop();
                _fade = null;
                done?.Invoke();
            }
        };
        timer.Start();
    }

    private void ApplyTheme()
    {
        if (_window.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }
    }

    private static Grid Footer(out TextBlock primaryVerb)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Xl, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(Space.Xl, 0, Space.Xl, 0) };
        row.Children.Add(Hint("Open", "Enter", out primaryVerb));
        row.Children.Add(Hint("More actions", "Ctrl+K", out _));
        return new Grid { Height = Metrics.FooterHeight, Children = { row } };
    }

    private static StackPanel Hint(string label, string gesture, out TextBlock text)
    {
        var hint = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm };
        text = Widgets.Text(label, TypeScale.Control, secondary: true);
        hint.Children.Add(text);
        hint.Children.Add(Widgets.Caps(gesture));
        return hint;
    }
}
