// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Reflection;
using Microsoft.Data.Sqlite;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.System;

namespace Yank.Windows;

internal sealed class YankWindow
{
    private const int TickMilliseconds = 420;
    private const int TickLength = 18;
    private const double TitleBarInset = 32;
    private const string PrivacyPolicyUrl = "https://github.com/koksalmehmet/yank/blob/main/PRIVACY.md";
    private const string SupportUrl = "https://github.com/koksalmehmet/yank/issues/new";

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly string[] _places = ["General", "Clipboard", "Launcher", "Sync", "About"];
    private readonly Dictionary<string, Button> _sidebarButtons = [];
    private readonly DispatcherTimer _countdownTimer = new() { Interval = TimeSpan.FromSeconds(1) };

    private ContentControl? _settingsFrame;
    private TextBox? _searchBox;
    private StackPanel? _settingsContent;
    private string _place = "General";
    private bool _filling;
    private bool _dialogOpen;
    private string? _arm;
    private Border? _launcherCap;
    private Border? _clipboardCap;
    private TextBlock? _syncStatusBlock;
    private TextBlock? _offerStatusBlock;
    private TextBlock? _countdownBlock;
    private StackPanel? _deviceList;
    private string _deviceKey = "";
    private string _lastStructureKey = "";
    private string _searchQuery = "";
    private string _excludedDraft = "";
    private string _syncMode = "create";
    private string _syncServer = "";
    private string _webClientDraft = "";
    private string _webClientError = "";
    private string _syncSecret = "";
    private string _pairingConfirmDraft = "";
    private bool _offerRenderedExpired;
    private Action? _copyRecoveryKeyAction;

    public YankWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Settings);
        _countdownTimer.Tick += (_, _) => UpdateCountdown();
        _window.AppWindow.Closing += (_, args) =>
        {
            if (!_host.Quitting)
            {
                args.Cancel = true;
                Hide();
            }
        };
        _host.Changed += OnHostChanged;
    }

    public Window Window => _window;

    public void ShowWelcome()
    {
        _place = "";
        _lastStructureKey = "";
        _offerRenderedExpired = false;
        _copyRecoveryKeyAction = null;
        _countdownTimer.Stop();
        _window.Content = Welcome();
        Chrome.PlaceCentered(_window, Metrics.WelcomeWidth, Metrics.WelcomeHeight, 0.5);
        _window.Activate();
        if (_window.Content is Control page)
        {
            page.Focus(FocusState.Programmatic);
        }
    }

    public void ShowSettings()
    {
        if (_place.Length == 0)
        {
            _place = "General";
        }

        EnsureSettingsShell();
        RefreshSettingsContent(activate: true);
    }

    public bool IsVisible => _window.AppWindow.IsVisible;
    public nint WindowHandle => Chrome.Handle(_window);

    public void Hide()
    {
        _countdownTimer.Stop();
        _window.AppWindow.Hide();
        _host.Lock.LockIfImmediate();
    }

    private void OnHostChanged()
    {
        if (_filling || !_window.AppWindow.IsVisible)
        {
            return;
        }

        if (_host.WelcomePending || _place.Length == 0)
        {
            _window.Content = Welcome();
            return;
        }

        if (_syncStatusBlock is not null)
        {
            _syncStatusBlock.Text = _host.SyncStatus;
        }

        if (_offerStatusBlock is not null)
        {
            _offerStatusBlock.Text = _host.OfferStatus;
        }

        var nextKey = SettingsStructureKey();
        if (string.Equals(nextKey, _lastStructureKey, StringComparison.Ordinal))
        {
            RefreshDeviceList();
            return;
        }

        RefreshSettingsContent(activate: false);
    }

    private void EnsureSettingsShell()
    {
        if (_settingsFrame is not null && ReferenceEquals(_window.Content, _settingsFrame))
        {
            return;
        }

        if (_settingsFrame is null)
        {
            _searchBox = new TextBox
            {
                PlaceholderText = "Search",
                Text = _searchQuery,
                FontFamily = Theme.Sans,
                FontSize = TypeScale.Input,
                Height = Metrics.RowHeight,
                BorderThickness = new Thickness(0),
                Background = Theme.Transparent,
                UseSystemFocusVisuals = true,
            };
            AutomationProperties.SetName(_searchBox, "Search");
            _searchBox.TextChanged += (_, _) =>
            {
                if (_filling)
                {
                    return;
                }

                _searchQuery = _searchBox.Text;
                FillSettingsContent();
            };

            _settingsContent = new StackPanel { Spacing = Space.Md };
            var scroll = new ScrollViewer
            {
                Content = _settingsContent,
                Padding = new Thickness(Space.Xxxl, Space.Md, Space.Xxxl, Space.Xl),
            };

            var sidebar = new StackPanel
            {
                Width = Metrics.SidebarWidth,
                Padding = new Thickness(Space.Lg, TitleBarInset + Space.Sm, Space.Lg, Space.Lg),
                Spacing = Space.Xxs,
            };
            sidebar.Children.Add(Widgets.Wordmark(TypeScale.Display));
            _sidebarButtons.Clear();
            foreach (var place in _places)
            {
                var name = place;
                var button = new Button
                {
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left,
                    Height = Metrics.RowHeight,
                };
                button.Click += (_, _) =>
                {
                    _place = name;
                    _searchQuery = "";
                    if (_searchBox is not null)
                    {
                        _filling = true;
                        _searchBox.Text = "";
                        _filling = false;
                    }

                    RefreshSettingsContent(activate: false);
                };
                _sidebarButtons[name] = button;
                sidebar.Children.Add(button);
            }

            var main = new Grid { Padding = new Thickness(0, TitleBarInset, 0, 0) };
            main.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            main.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            main.Children.Add(_searchBox);
            Grid.SetRow(scroll, 1);
            main.Children.Add(scroll);

            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Metrics.SidebarWidth) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.Children.Add(sidebar);
            Grid.SetColumn(main, 1);
            grid.Children.Add(main);

            _settingsFrame = Frame(grid);
        }

        _window.Content = _settingsFrame;
    }

    private void RefreshSettingsContent(bool activate)
    {
        EnsureSettingsShell();
        _filling = true;
        _syncStatusBlock = null;
        _offerStatusBlock = null;
        _countdownBlock = null;
        _deviceList = null;
        _deviceKey = "";
        _offerRenderedExpired = false;
        _copyRecoveryKeyAction = null;
        _lastStructureKey = SettingsStructureKey();
        if (_settingsFrame is not null)
        {
            _settingsFrame.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        UpdateSidebarVisuals();
        FillSettingsContent();
        _filling = false;
        UpdateCountdownTimer();
        if (activate)
        {
            Chrome.PlaceCentered(_window, Metrics.SettingsWidth, Metrics.SettingsHeight, 0.5);
            _window.Activate();
            _settingsFrame?.Focus(FocusState.Programmatic);
        }
    }

    private void UpdateSidebarVisuals()
    {
        foreach (var (name, button) in _sidebarButtons)
        {
            var active = name == _place;
            button.Content = Widgets.Text(name, TypeScale.Input, semibold: active);
            button.Background = active ? Theme.Selection : Theme.Transparent;
            button.BorderThickness = new Thickness(active ? 3 : 0, 0, 0, 0);
            button.BorderBrush = Theme.AccentInk;
        }
    }

    private void FillSettingsContent()
    {
        if (_settingsContent is null)
        {
            return;
        }

        _settingsContent.Children.Clear();
        _offerRenderedExpired = false;
        _copyRecoveryKeyAction = null;
        var query = _searchQuery.Trim();
        var blocks = Blocks().Where(block => query.Length == 0 ? block.Place == _place : Matches(block, query)).ToList();
        if (blocks.Count == 0 && query.Length > 0)
        {
            var empty = new StackPanel
            {
                Spacing = Space.Xs,
                Padding = new Thickness(0, Space.Xxxl, 0, Space.Xxxl),
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            var title = Widgets.Text("No matching settings", TypeScale.Title, semibold: true);
            title.HorizontalAlignment = HorizontalAlignment.Center;
            var detail = Widgets.Text($"No settings match “{query}”.", TypeScale.Control, secondary: true);
            detail.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Children.Add(title);
            empty.Children.Add(detail);
            _settingsContent.Children.Add(empty);
            return;
        }

        var seen = "";
        foreach (var block in blocks)
        {
            if (query.Length > 0 && block.Place != seen)
            {
                seen = block.Place;
                var heading = Widgets.Text(block.Place, TypeScale.Control, secondary: true, semibold: true);
                heading.Height = Metrics.SectionHeight;
                _settingsContent.Children.Add(heading);
            }

            _settingsContent.Children.Add(block.Build());
        }
    }

    private void UpdateCountdownTimer()
    {
        var expiresAt = _host.OfferCode.Length > 0 && _host.OfferExpiresAt > 0
            ? _host.OfferExpiresAt
            : _host.JoinConfirmation.Length > 0 && _host.JoinExpiresAt > 0
                ? _host.JoinExpiresAt
                : 0;
        if (_countdownBlock is null || expiresAt <= 0)
        {
            _countdownTimer.Stop();
            return;
        }

        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var (remaining, _) = Widgets.FormatCountdown(expiresAt, now);
        if (remaining == 0)
        {
            _countdownTimer.Stop();
            if (_host.OfferCode.Length > 0 && !_offerRenderedExpired && !_host.OfferWaitingForDevice)
            {
                _offerRenderedExpired = true;
                RefreshSettingsContent(activate: false);
            }
            else
            {
                _countdownBlock.Text = "Expired";
            }

            return;
        }

        UpdateCountdown();
        if (Widgets.FormatCountdown(expiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds()).Remaining > 0 && !_countdownTimer.IsEnabled)
        {
            _countdownTimer.Start();
        }
    }

    private void UpdateCountdown()
    {
        if (_countdownBlock is null || !_window.AppWindow.IsVisible)
        {
            _countdownTimer.Stop();
            return;
        }

        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        if (_host.OfferCode.Length > 0 && _host.OfferExpiresAt > 0)
        {
            var (remaining, formatted) = Widgets.FormatCountdown(_host.OfferExpiresAt, now);
            _countdownBlock.Text = remaining == 0 ? "Expired" : $"Expires in {formatted}";
            if (remaining == 0)
            {
                _countdownTimer.Stop();
                if (!_offerRenderedExpired && !_host.OfferWaitingForDevice)
                {
                    _offerRenderedExpired = true;
                    RefreshSettingsContent(activate: false);
                }
            }
        }
        else if (_host.JoinConfirmation.Length > 0 && _host.JoinExpiresAt > 0)
        {
            var (remaining, formatted) = Widgets.FormatCountdown(_host.JoinExpiresAt, now);
            _countdownBlock.Text = remaining == 0 ? "Expired" : $"Waiting · expires in {formatted}";
            if (remaining == 0)
            {
                _countdownTimer.Stop();
            }
        }
        else
        {
            _countdownTimer.Stop();
        }
    }

    private string SettingsStructureKey() => string.Join('|',
        _place,
        Theme.Dark ? "1" : "0",
        _host.AccentId,
        _host.StartWithWindows ? "1" : "0",
        _host.Paused ? "1" : "0",
        _host.HistoryLimit.ToString(CultureInfo.InvariantCulture),
        _host.RetentionDays.ToString(CultureInfo.InvariantCulture),
        _host.AppSort,
        _host.LauncherKey.Text,
        _host.ClipboardKey.Text,
        _arm ?? "",
        _host.HasAccount ? "1" : "0",
        _host.Server,
        _host.WebClientAddress,
        _host.RecoveryKey is null ? "0" : "1",
        _host.IsSyncing ? "1" : "0",
        _host.SyncBusy ? "1" : "0",
        _host.SyncError,
        _host.OfferCode,
        _host.OfferExpiresAt.ToString(CultureInfo.InvariantCulture),
        _host.OfferAwaitingConfirmation ? "1" : "0",
        _host.OfferWaitingForDevice ? "1" : "0",
        _host.JoinConfirmation,
        _host.JoinExpiresAt.ToString(CultureInfo.InvariantCulture),
        _host.Lock.IsEnabled ? "1" : "0",
        ((int)_host.Lock.Timeout).ToString(CultureInfo.InvariantCulture),
        _host.Lock.IsLocked ? "1" : "0",
        _host.Lock.IsAuthenticating ? "1" : "0",
        _host.Lock.ErrorMessage ?? "",
        string.Join(',', _host.Excluded()));

    private void RefreshDeviceList()
    {
        if (_deviceList is null)
        {
            return;
        }

        var devices = _host.PairedDevices();
        var key = DeviceKey(devices);
        if (string.Equals(key, _deviceKey, StringComparison.Ordinal))
        {
            return;
        }

        FillDeviceList(_deviceList, devices, key);
    }

    private void FillDeviceList(StackPanel list, IReadOnlyList<(string Name, string Platform)> devices, string key)
    {
        _deviceKey = key;
        list.Children.Clear();
        if (devices.Count == 0)
        {
            list.Visibility = Visibility.Collapsed;
            return;
        }

        list.Visibility = Visibility.Visible;
        list.Children.Add(Widgets.Text("Devices", TypeScale.Control, secondary: true, semibold: true));
        foreach (var (name, platform) in devices)
        {
            list.Children.Add(Widgets.Text(name + " · " + platform, TypeScale.Input));
        }
    }

    private static string DeviceKey(IReadOnlyList<(string Name, string Platform)> devices) =>
        string.Join('\n', devices.Select(device => device.Name + "\u001f" + device.Platform));

    private UIElement Welcome()
    {
        var root = new StackPanel
        {
            Padding = new Thickness(Space.Xxxl, TitleBarInset + Space.Lg, Space.Xxxl, Space.Xxxl),
            Spacing = Space.Lg,
            VerticalAlignment = VerticalAlignment.Center,
        };
        root.Children.Add(Widgets.Wordmark(TypeScale.Display));
        root.Children.Add(WelcomeKeyRow("Clipboard", _host.ClipboardKey.Text, "clipboard", out _clipboardCap));
        if (!_host.ClipboardRegistered)
        {
            var note = Widgets.Text($"Windows uses {_host.ClipboardKey.Text}. Pick another shortcut.", TypeScale.Control);
            note.Foreground = Theme.Danger;
            note.TextWrapping = TextWrapping.Wrap;
            root.Children.Add(note);
        }

        root.Children.Add(WelcomeKeyRow("Open Yank", _host.LauncherKey.Text, "launcher", out _launcherCap));
        if (!_host.LauncherRegistered)
        {
            var warnRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
            var warn = Widgets.Text($"Windows uses {_host.LauncherKey.Text}.", TypeScale.Control);
            warn.Foreground = Theme.Danger;
            warnRow.Children.Add(warn);
            if (_host.LauncherKey.Text == HotkeyGesture.LauncherDefault.Text)
            {
                var alternate = Widgets.Quiet("Use Ctrl+Alt+Space");
                alternate.Click += (_, _) =>
                {
                    if (_host.SetLauncherKey(HotkeyGesture.AlternateLauncher))
                    {
                        ShowWelcome();
                    }
                };
                warnRow.Children.Add(alternate);
            }

            root.Children.Add(warnRow);
        }

        var start = Widgets.Primary("Start");
        start.Click += (_, _) => PlayStart(start);
        root.Children.Add(start);
        return Frame(root);
    }

    private Grid WelcomeKeyRow(string title, string gesture, string which, out Border cap)
    {
        var grid = new Grid { Height = Metrics.RowHeight };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var label = Widgets.Text(title, TypeScale.Input);
        grid.Children.Add(label);

        var button = new Button
        {
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Md),
            Padding = new Thickness(Space.Md, Space.Xs, Space.Md, Space.Xs),
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (_arm == which)
        {
            button.Content = Widgets.Text("Press a key…", TypeScale.Input, secondary: true);
            cap = new Border();
        }
        else
        {
            var caps = Widgets.Caps(gesture);
            cap = caps.Children.Count > 0 && caps.Children[0] is Border first ? first : new Border();
            button.Content = caps;
        }

        AutomationProperties.SetName(button, $"Change {title} shortcut, currently {gesture}");
        button.Click += (_, _) =>
        {
            _arm = which;
            _window.Content = Welcome();
            if (_window.Content is Control page)
            {
                page.Focus(FocusState.Programmatic);
            }
        };
        Grid.SetColumn(button, 1);
        grid.Children.Add(button);
        return grid;
    }

    private void PlayStart(Button start)
    {
        if (_launcherCap is not null)
        {
            Widgets.Press(_launcherCap);
        }

        if (_clipboardCap is not null)
        {
            Widgets.Press(_clipboardCap);
        }

        var tick = new Microsoft.UI.Xaml.Shapes.Path
        {
            Stroke = Theme.OnAmber,
            StrokeThickness = 2,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeDashArray = new DoubleCollection { TickLength, TickLength },
            StrokeDashOffset = Motion.Effects ? TickLength : 0,
            Data = TickMark(),
            Width = 18,
            Height = 16,
        };
        start.Content = tick;
        start.IsEnabled = false;
        if (!Motion.Effects)
        {
            _host.FinishWelcome();
            return;
        }

        var started = Environment.TickCount64;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        timer.Tick += (_, _) =>
        {
            var t = Math.Clamp((Environment.TickCount64 - started) / (double)TickMilliseconds, 0, 1);
            tick.StrokeDashOffset = TickLength * (1 - t);
            if (t >= 1)
            {
                timer.Stop();
                _host.FinishWelcome();
            }
        };
        timer.Start();
    }

    private IEnumerable<Block> Blocks()
    {
        yield return new Block("General", "Start with Windows", ["startup", "login"], () => ToggleRow("Start with Windows", _host.StartWithWindows, _host.SetStartWithWindows));
        yield return new Block("General", "Accent", ["accent", "color", "colour", "theme"], AccentRow);
        yield return new Block("General", "Pause capture", ["pause"], () => ToggleRow("Pause capture", _host.Paused, value =>
        {
            if (value != _host.Paused)
            {
                _host.TogglePause();
            }
        }));
        yield return new Block(
            "General",
            "Lock Yank",
            ["lock", "touch id", "face id", "biometric", "password", "windows hello", "hello", "privacy"],
            () => ToggleRow("Lock Yank", _host.Lock.IsEnabled, value =>
            {
                if (value != _host.Lock.IsEnabled)
                {
                    _ = _host.SetAppLockEnabledAsync(value, Chrome.Handle(_window));
                }
            }));
        if (_host.Lock.IsEnabled)
        {
            yield return new Block(
                "General",
                "Require after",
                ["lock", "touch id", "face id", "biometric", "password", "windows hello", "hello", "timeout", "idle", "after"],
                LockTimeoutRow);
        }

        yield return new Block("Clipboard", "History limit", ["history", "limit", "count"], HistoryLimitRow);
        yield return new Block("Clipboard", "Keep for", ["retention", "days", "expire", "age", "history"], RetentionRow);
        yield return new Block("Clipboard", "Never keep copies from", ["password", "exclude", "app"], Excluded);
        yield return new Block("Clipboard", "Clear clipboard history", ["clear", "delete", "erase", "history"], ClearHistoryRow);
        yield return new Block("Launcher", "Open Yank", ["hotkey", "shortcut", "space"], () => KeyButton("Open Yank", _host.LauncherKey.Text, "launcher"));
        yield return new Block("Launcher", "Clipboard", ["hotkey", "shortcut", "paste"], () => KeyButton("Clipboard", _host.ClipboardKey.Text, "clipboard"));
        yield return new Block("Launcher", "Applications", ["sort", "apps"], SortRow);
        yield return new Block("Sync", "Sync", ["server", "account", "pair", "recovery", "sync", "devices", "headers"], SyncBlock);
        yield return new Block("About", "About", ["version", "privacy", "support"], About);
    }

    private UIElement AccentRow()
    {
        var swatches = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Sm, VerticalAlignment = VerticalAlignment.Center };
        foreach (var accent in Accents.All)
        {
            var choice = accent;
            var selected = string.Equals(choice.Id, _host.AccentId, StringComparison.OrdinalIgnoreCase);
            var btn = new Button
            {
                Width = 24,
                Height = 24,
                Padding = new Thickness(0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(choice.Fill),
                BorderBrush = selected ? Theme.Ink : Theme.Transparent,
                BorderThickness = new Thickness(selected ? 2 : 0),
                Content = selected
                    ? new TextBlock
                    {
                        Text = "\uE73E",
                        FontFamily = new FontFamily("Segoe Fluent Icons, Segoe MDL2 Assets"),
                        FontSize = TypeScale.Control,
                        Foreground = new SolidColorBrush(choice.OnAccent),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    }
                    : null,
            };
            AutomationProperties.SetName(btn, choice.Label);
            AutomationProperties.SetItemStatus(btn, selected ? "Selected" : "");
            ToolTipService.SetToolTip(btn, choice.Label);
            btn.Click += (_, _) => _host.SetAccent(choice.Id);
            swatches.Children.Add(btn);
        }

        return Row("Accent", swatches);
    }

    private UIElement HistoryLimitRow()
    {
        var box = new NumberBox
        {
            Value = _host.HistoryLimit,
            Minimum = 1,
            Maximum = Metrics.HistoryLimitMax,
            SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
            Width = 120,
        };
        AutomationProperties.SetName(box, "History limit");
        var suppressing = false;
        box.ValueChanged += async (_, args) =>
        {
            if (suppressing || double.IsNaN(args.NewValue))
            {
                return;
            }

            var next = Math.Clamp((int)args.NewValue, 1, Metrics.HistoryLimitMax);
            if (next == _host.HistoryLimit)
            {
                return;
            }

            var affected = next < _host.HistoryLimit ? _host.CountExcessClips(next) : 0;
            if (affected == 0)
            {
                _host.SetHistoryLimit(next);
                return;
            }

            var noun = affected == 1 ? "clip" : "clips";
            var scope = _host.HasAccount ? "on this computer and your synced devices" : "on this computer";
            var confirmed = await ConfirmDestructiveAsync(
                "Lower history limit?",
                $"This permanently deletes {affected} {noun} {scope}.",
                "Delete clips");
            if (confirmed)
            {
                _host.SetHistoryLimit(next);
            }
            else
            {
                suppressing = true;
                box.Value = _host.HistoryLimit;
                suppressing = false;
            }
        };
        return Row("History limit", box);
    }

    private UIElement RetentionRow()
    {
        int[] options = [7, 30, 90, 0];
        var selectedIndex = Array.IndexOf(options, _host.RetentionDays);
        if (selectedIndex < 0)
        {
            selectedIndex = 3;
        }

        var box = new ComboBox { Width = 160, SelectedIndex = selectedIndex };
        AutomationProperties.SetName(box, "Keep for");
        box.Items.Add("7 days");
        box.Items.Add("30 days");
        box.Items.Add("90 days");
        box.Items.Add("Forever");
        var suppressing = false;
        box.SelectionChanged += async (_, _) =>
        {
            if (suppressing || box.SelectedIndex < 0 || box.SelectedIndex >= options.Length)
            {
                return;
            }

            var nextDays = options[box.SelectedIndex];
            var prevDays = _host.RetentionDays;
            if (nextDays == prevDays)
            {
                return;
            }

            var shorter = nextDays > 0 && (prevDays == 0 || nextDays < prevDays);
            var affected = shorter ? _host.CountOlderClips(nextDays) : 0;
            if (affected == 0)
            {
                _host.SetRetentionDays(nextDays);
                return;
            }

            var noun = affected == 1 ? "clip" : "clips";
            var scope = _host.HasAccount ? "on this computer and your synced devices" : "on this computer";
            var confirmed = await ConfirmDestructiveAsync(
                "Shorten history retention?",
                $"This permanently deletes {affected} older {noun} {scope}.",
                "Delete clips");
            if (confirmed)
            {
                _host.SetRetentionDays(nextDays);
            }
            else
            {
                suppressing = true;
                box.SelectedIndex = Array.IndexOf(options, prevDays);
                suppressing = false;
            }
        };
        return Row("Keep for", box);
    }

    private UIElement ClearHistoryRow()
    {
        var label = _host.HasAccount ? "Clear history on all devices" : "Clear history";
        var button = Widgets.Quiet(label);
        if (button.Content is TextBlock tb)
        {
            tb.Foreground = Theme.Danger;
        }

        button.Click += async (_, _) =>
        {
            var body = _host.HasAccount
                ? "This permanently deletes all saved clips on this computer and your synced devices."
                : "This permanently deletes all saved clips on this computer.";
            if (await ConfirmDestructiveAsync("Clear clipboard history?", body, "Clear history"))
            {
                _host.ClearClipboardHistory();
            }
        };
        return Row("Clear clipboard history", button);
    }

    private UIElement Excluded()
    {
        var stack = new StackPanel { Spacing = Space.Xs };
        stack.Children.Add(Widgets.Text("Never keep copies from", TypeScale.Input));
        var add = new TextBox
        {
            PlaceholderText = "Program",
            Text = _excludedDraft,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
            Height = Metrics.RowHeight,
            Background = Theme.Group,
        };
        AutomationProperties.SetName(add, "Program");
        add.TextChanged += (_, _) => _excludedDraft = add.Text;
        add.KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Enter)
            {
                args.Handled = true;
                var value = add.Text;
                _excludedDraft = "";
                add.Text = "";
                _host.AddExcluded(value);
            }
        };
        stack.Children.Add(add);
        foreach (var name in _host.Excluded())
        {
            var row = Row(name, RemoveButton(name));
            stack.Children.Add(row);
        }

        return stack;
    }

    private Button RemoveButton(string name)
    {
        var button = Widgets.Quiet("Remove");
        button.Click += (_, _) => _host.RemoveExcluded(name);
        return button;
    }

    private UIElement SortRow()
    {
        var box = new ComboBox { Width = 160, SelectedIndex = _host.AppSort switch { "recent" => 1, "name" => 2, _ => 0 } };
        AutomationProperties.SetName(box, "Applications sort order");
        box.Items.Add("Most used");
        box.Items.Add("Recent");
        box.Items.Add("Name");
        box.SelectionChanged += (_, _) => _host.SetAppSort(box.SelectedIndex switch { 1 => "recent", 2 => "name", _ => "most" });
        return Row("Applications", box);
    }

    private UIElement LockTimeoutRow()
    {
        var index = Array.IndexOf(AppLockTimeoutMeta.All, _host.Lock.Timeout);
        var box = new ComboBox
        {
            Width = 160,
            SelectedIndex = index >= 0 ? index : 2,
            IsEnabled = _host.Lock.IsEnabled,
        };
        AutomationProperties.SetName(box, "Require after");
        foreach (var choice in AppLockTimeoutMeta.All)
        {
            box.Items.Add(AppLockTimeoutMeta.Label(choice));
        }

        box.SelectionChanged += (_, _) =>
        {
            if (box.SelectedIndex >= 0 && box.SelectedIndex < AppLockTimeoutMeta.All.Length)
            {
                _host.SetAppLockTimeout(AppLockTimeoutMeta.All[box.SelectedIndex]);
            }
        };
        return Row("Require after", box);
    }

    private UIElement SyncBlock()
    {
        var stack = new StackPanel { Spacing = Space.Md };
        if (_host.Lock.IsLocked)
        {
            var recoveryPending = _host.RecoveryKey is not null;
            if (!recoveryPending && _host.HasAccount)
            {
                stack.Children.Add(Widgets.Text(_host.Server, TypeScale.Input, secondary: true));
                _syncStatusBlock = Widgets.Text(_host.SyncStatus, TypeScale.Control, secondary: true);
                stack.Children.Add(_syncStatusBlock);
            }

            stack.Children.Add(Widgets.Text(recoveryPending ? "Unlock to view recovery key" : "Unlock to change sync settings", TypeScale.Input, semibold: true));
            if (_host.Lock.ErrorMessage is string error && error.Length > 0)
            {
                var errBlock = Widgets.Text(error, TypeScale.Control);
                errBlock.Foreground = Theme.Danger;
                errBlock.TextWrapping = TextWrapping.Wrap;
                stack.Children.Add(errBlock);
            }

            var reason = recoveryPending ? "Unlock Yank to view your recovery key" : "Unlock Yank to change sync settings";
            var unlock = Widgets.Primary(_host.Lock.IsAuthenticating ? "Unlocking…" : "Unlock");
            unlock.IsEnabled = !_host.Lock.IsAuthenticating;
            unlock.Click += (_, _) => _ = _host.Lock.UnlockAsync(Chrome.Handle(_window), reason);
            stack.Children.Add(unlock);
            return stack;
        }

        if (_host.RecoveryKey is string recovery)
        {
            stack.Children.Add(Widgets.Text("Save your recovery key", TypeScale.Title, semibold: true));
            var keyText = new TextBlock
            {
                Text = Widgets.FormatGroupedCode(recovery, 5),
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Title,
                Foreground = Theme.Ink,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = false,
            };
            var keyPlate = new Border
            {
                Background = Theme.Group,
                CornerRadius = new CornerRadius(Radius.Md),
                Padding = new Thickness(Space.Lg),
                Child = keyText,
            };
            stack.Children.Add(keyPlate);

            var consequence = Widgets.Text("Yank shows this key once. Anyone with the key can read your synced clips.", TypeScale.Control, secondary: true);
            consequence.TextWrapping = TextWrapping.Wrap;
            stack.Children.Add(consequence);

            var copyErr = Widgets.Text("", TypeScale.Control);
            copyErr.Foreground = Theme.Danger;
            copyErr.TextWrapping = TextWrapping.Wrap;
            copyErr.Visibility = Visibility.Collapsed;
            stack.Children.Add(copyErr);

            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
            var copy = Widgets.Quiet("Copy");
            copy.VerticalAlignment = VerticalAlignment.Top;
            void CopyRecoveryWithFeedback()
            {
                if (_host.CopyRecoveryKey())
                {
                    copyErr.Visibility = Visibility.Collapsed;
                    FlashCopied(copy);
                }
                else
                {
                    copyErr.Text = "Could not copy recovery key.";
                    copyErr.Visibility = Visibility.Visible;
                }
            }

            _copyRecoveryKeyAction = CopyRecoveryWithFeedback;
            copy.Click += (_, _) => CopyRecoveryWithFeedback();
            actions.Children.Add(copy);
            actions.Children.Add(Widgets.HoldConfirm("I saved it", () => _host.RecoverySaved()));
            stack.Children.Add(actions);
            return stack;
        }

        if (_host.HasAccount)
        {
            stack.Children.Add(Widgets.Text(_host.Server, TypeScale.Input, secondary: true));
            _syncStatusBlock = Widgets.Text(_host.SyncStatus, TypeScale.Control, secondary: true);
            _syncStatusBlock.TextWrapping = TextWrapping.Wrap;
            stack.Children.Add(_syncStatusBlock);
            stack.Children.Add(HeadersSection(() => _host.Server));
            _deviceList = new StackPanel { Spacing = Space.Md };
            var devices = _host.PairedDevices();
            FillDeviceList(_deviceList, devices, DeviceKey(devices));
            stack.Children.Add(_deviceList);

            if (_webClientDraft.Length == 0 && _host.WebClientAddress.Length > 0)
            {
                _webClientDraft = _host.WebClientAddress;
            }

            var webClient = Field("Web client address");
            webClient.PlaceholderText = "https://yank.example.com";
            webClient.Text = _webClientDraft;
            webClient.TextChanged += (_, _) =>
            {
                _webClientDraft = webClient.Text;
                _webClientError = "";
            };
            var saveWebClient = Widgets.Quiet("Save web client");
            saveWebClient.Click += (_, _) =>
            {
                var err = _host.SetWebClientAddress(_webClientDraft);
                _webClientError = err ?? "";
                if (err is null)
                {
                    _webClientDraft = _host.WebClientAddress;
                }

                RefreshSettingsContent(activate: false);
            };
            stack.Children.Add(webClient);
            if (_webClientError.Length > 0)
            {
                var webErr = Widgets.Text(_webClientError, TypeScale.Control);
                webErr.Foreground = Theme.Danger;
                webErr.TextWrapping = TextWrapping.Wrap;
                stack.Children.Add(webErr);
            }

            stack.Children.Add(saveWebClient);
            if (_host.OfferCode.Length == 0)
            {
                var now = Widgets.Primary(_host.IsSyncing ? "Syncing…" : "Sync now");
                now.IsEnabled = !_host.IsSyncing;
                now.Click += (_, _) => _host.SyncNow();
                stack.Children.Add(now);
            }

            if (_host.OfferCode.Length > 0)
            {
                var nowUnix = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                var (remaining, formatted) = Widgets.FormatCountdown(_host.OfferExpiresAt, nowUnix);
                var expired = remaining == 0 && !_host.OfferWaitingForDevice;
                _offerRenderedExpired = expired;

                if (!expired && !_host.OfferWaitingForDevice)
                {
                    stack.Children.Add(Widgets.QrCode(_host.OfferQrPayload, 168));
                    var codeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
                    var codeText = new TextBlock
                    {
                        Text = _host.OfferCode,
                        FontFamily = Theme.Mono,
                        FontSize = TypeScale.Title,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        Foreground = Theme.Ink,
                        VerticalAlignment = VerticalAlignment.Center,
                    };
                    var copyCode = Widgets.Quiet("Copy");
                    copyCode.Click += (_, _) =>
                    {
                        if (_host.CopyTextSafe(_host.OfferCode, excludeFromHistory: true))
                        {
                            FlashCopied(copyCode);
                        }
                        else
                        {
                            _host.ShowHud("Could not copy pairing code.", undo: false);
                        }
                    };
                    codeRow.Children.Add(codeText);
                    codeRow.Children.Add(copyCode);
                    stack.Children.Add(codeRow);
                }

                _countdownBlock = Widgets.Text(expired ? "Expired" : $"Expires in {formatted}", TypeScale.Control, secondary: true);
                stack.Children.Add(_countdownBlock);

                _offerStatusBlock = Widgets.Text(_host.OfferStatus, TypeScale.Control, secondary: true);
                _offerStatusBlock.TextWrapping = TextWrapping.Wrap;
                stack.Children.Add(_offerStatusBlock);

                if (_host.SyncError.Length > 0)
                {
                    var offerErr = Widgets.Text(_host.SyncError, TypeScale.Control);
                    offerErr.Foreground = Theme.Danger;
                    offerErr.TextWrapping = TextWrapping.Wrap;
                    stack.Children.Add(offerErr);
                }

                if (!expired && _host.OfferAwaitingConfirmation)
                {
                    var confirm = Field("Confirmation code");
                    confirm.Text = _pairingConfirmDraft;
                    confirm.TextChanged += (_, _) => _pairingConfirmDraft = confirm.Text;
                    stack.Children.Add(confirm);
                    var pair = Widgets.Primary(_host.SyncBusy ? "Pairing…" : "Pair");
                    pair.IsEnabled = !_host.SyncBusy;
                    pair.Click += (_, _) => _host.ApproveOffer(_pairingConfirmDraft);
                    stack.Children.Add(pair);
                }

                var offerActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
                if (expired)
                {
                    var newCode = Widgets.Primary("New code");
                    newCode.Click += (_, _) =>
                    {
                        _pairingConfirmDraft = "";
                        _host.BeginOffer(_host.Server);
                    };
                    offerActions.Children.Add(newCode);
                }

                var cancel = Widgets.Quiet("Cancel");
                cancel.Click += (_, _) =>
                {
                    _pairingConfirmDraft = "";
                    _host.CancelPairing();
                };
                offerActions.Children.Add(cancel);
                stack.Children.Add(offerActions);
            }
            else
            {
                if (_host.SyncError.Length > 0)
                {
                    var syncErr = Widgets.Text(_host.SyncError, TypeScale.Control);
                    syncErr.Foreground = Theme.Danger;
                    syncErr.TextWrapping = TextWrapping.Wrap;
                    stack.Children.Add(syncErr);
                }

                var offer = Widgets.Quiet("Add device…");
                offer.Click += (_, _) =>
                {
                    _pairingConfirmDraft = "";
                    _host.BeginOffer(_host.Server);
                };
                stack.Children.Add(offer);
            }

            var disconnect = Widgets.Quiet("Disconnect sync");
            if (disconnect.Content is TextBlock disconnectLabel)
            {
                disconnectLabel.Foreground = Theme.Danger;
            }

            disconnect.Click += async (_, _) =>
            {
                var confirmed = await ConfirmDestructiveAsync(
                    "Turn off server sync?",
                    "This computer leaves the account. Your clips stay on this computer. To sync again, add it with a pairing code or your recovery key.",
                    "Turn off");
                if (confirmed)
                {
                    _pairingConfirmDraft = "";
                    _host.ForgetServer();
                }
            };
            stack.Children.Add(disconnect);
            return stack;
        }

        if (_host.JoinConfirmation.Length > 0)
        {
            stack.Children.Add(Widgets.Text("Confirmation code", TypeScale.Control, secondary: true));
            var confRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
            var confText = new TextBlock
            {
                Text = _host.JoinConfirmation,
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Stat,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                Foreground = Theme.Ink,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var copyConf = Widgets.Quiet("Copy");
            copyConf.Click += (_, _) =>
            {
                if (_host.CopyTextSafe(_host.JoinConfirmation, excludeFromHistory: true))
                {
                    FlashCopied(copyConf);
                }
                else
                {
                    _host.ShowHud("Could not copy confirmation code.", undo: false);
                }
            };
            confRow.Children.Add(confText);
            confRow.Children.Add(copyConf);
            stack.Children.Add(confRow);

            var (joinRemaining, formatted) = Widgets.FormatCountdown(_host.JoinExpiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            _countdownBlock = Widgets.Text(joinRemaining == 0 ? "Expired" : $"Waiting · expires in {formatted}", TypeScale.Control, secondary: true);
            stack.Children.Add(_countdownBlock);

            var cancel = Widgets.Quiet("Cancel");
            cancel.Click += (_, _) => _host.CancelPairing();
            stack.Children.Add(cancel);
            return stack;
        }

        _syncStatusBlock = Widgets.Text(_host.SyncStatus, TypeScale.Input, secondary: true);
        stack.Children.Add(_syncStatusBlock);

        var methodBox = new ComboBox
        {
            Width = 220,
            SelectedIndex = _syncMode switch { "join" => 1, "recover" => 2, _ => 0 },
            IsEnabled = !_host.SyncBusy,
        };
        AutomationProperties.SetName(methodBox, "Sync method");
        methodBox.Items.Add("New account");
        methodBox.Items.Add("Join with a code");
        methodBox.Items.Add("Use recovery key");
        stack.Children.Add(Row("Method", methodBox));

        var server = Field("Server address");
        server.Text = _syncServer;
        server.IsEnabled = !_host.SyncBusy;
        var headers = HeadersSection(() => _syncServer);
        server.TextChanged += (_, _) =>
        {
            _syncServer = server.Text;
            headers.IsExpanded = false;
        };

        var secretPassword = new PasswordBox
        {
            PlaceholderText = _syncMode == "recover" ? "Recovery key" : "Enrol token",
            Password = _syncSecret,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
            Height = Metrics.RowHeight,
            Background = Theme.Group,
            IsEnabled = !_host.SyncBusy,
        };
        secretPassword.PasswordChanged += (_, _) => _syncSecret = secretPassword.Password;

        var pairingField = Field("Pairing code");
        pairingField.Text = _syncSecret;
        pairingField.IsEnabled = !_host.SyncBusy;
        pairingField.TextChanged += (_, _) => _syncSecret = pairingField.Text;

        var primaryLabel = _syncMode switch
        {
            "join" => _host.SyncBusy ? "Joining…" : "Join",
            "recover" => _host.SyncBusy ? "Recovering…" : "Use recovery key",
            _ => _host.SyncBusy ? "Creating account…" : "Create account",
        };
        var primary = Widgets.Primary(primaryLabel);
        primary.IsEnabled = !_host.SyncBusy;

        var form = new StackPanel { Spacing = Space.Md };
        void ShowMode(string next)
        {
            _syncMode = next;
            headers.IsExpanded = false;
            form.Children.Clear();
            form.Children.Add(server);
            form.Children.Add(headers);
            if (next == "join")
            {
                pairingField.Text = _syncSecret;
                AutomationProperties.SetName(pairingField, "Pairing code");
                form.Children.Add(pairingField);
            }
            else
            {
                var label = next == "recover" ? "Recovery key" : "Enrol token";
                secretPassword.PlaceholderText = label;
                secretPassword.Password = _syncSecret;
                AutomationProperties.SetName(secretPassword, label);
                form.Children.Add(secretPassword);
            }

            if (_host.SyncError.Length > 0)
            {
                var err = Widgets.Text(_host.SyncError, TypeScale.Control);
                err.Foreground = Theme.Danger;
                err.TextWrapping = TextWrapping.Wrap;
                form.Children.Add(err);
            }

            var btnText = next switch
            {
                "join" => _host.SyncBusy ? "Joining…" : "Join",
                "recover" => _host.SyncBusy ? "Recovering…" : "Use recovery key",
                _ => _host.SyncBusy ? "Creating account…" : "Create account",
            };
            var caption = Widgets.Text(btnText, TypeScale.Input, semibold: true);
            caption.Foreground = Theme.OnAmber;
            primary.Content = caption;
            form.Children.Add(primary);
        }

        methodBox.SelectionChanged += (_, _) =>
        {
            var next = methodBox.SelectedIndex switch { 1 => "join", 2 => "recover", _ => "create" };
            if (next != _syncMode)
            {
                _syncSecret = "";
                _host.ClearSyncError();
                ShowMode(next);
            }
        };

        primary.Click += (_, _) =>
        {
            if (_syncMode == "join")
            {
                _host.Join(_syncServer, _syncSecret);
            }
            else if (_syncMode == "recover")
            {
                _host.UseRecovery(_syncServer, _syncSecret);
            }
            else
            {
                _host.CreateAccount(_syncServer, _syncSecret);
            }
        };

        ShowMode(_syncMode);
        stack.Children.Add(form);
        return stack;
    }

    private Expander HeadersSection(Func<string> address)
    {
        var body = new StackPanel { Spacing = Space.Md };
        var error = Widgets.Text("", TypeScale.Control);
        error.Foreground = Theme.Danger;
        error.TextWrapping = TextWrapping.Wrap;
        var section = new Expander
        {
            Header = "Headers",
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };

        void Run(Action action)
        {
            error.Text = "";
            try
            {
                action();
            }
            catch (Exception ex) when (ex is FormatException or InvalidOperationException)
            {
                error.Text = ex.Message;
            }
            catch (SqliteException)
            {
                error.Text = "Windows could not access the saved headers.";
            }
        }

        void ShowList(int? focusPosition = null)
        {
            body.Children.Clear();
            var origin = ServerAddress.Canonical(address());
            if (!ServerAddress.AllowsPlainHttp(origin))
            {
                throw new FormatException("Plain HTTP is only used for a server on this machine.");
            }

            var headers = _host.LoadSyncHeaders(origin);
            Button? focus = null;
            for (var index = 0; index < headers.Count; index++)
            {
                var position = index;
                var name = headers[position].Name;
                var edit = Widgets.Quiet("Edit");
                AutomationProperties.SetName(edit, "Edit " + name);
                edit.Click += (_, _) => Run(() => ShowEditor(origin, position));
                if (position == focusPosition)
                {
                    focus = edit;
                }

                var remove = Widgets.Quiet("Remove");
                AutomationProperties.SetName(remove, "Remove " + name);
                remove.Click += (_, _) => Run(() =>
                {
                    var updated = _host.LoadSyncHeaders(origin).ToList();
                    updated.RemoveAt(position);
                    _host.SaveSyncHeaders(origin, updated);
                    ShowList(position);
                });
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
                actions.Children.Add(edit);
                actions.Children.Add(remove);
                body.Children.Add(Row(name, actions));
            }

            var add = Widgets.Quiet("Add");
            add.IsEnabled = headers.Count < SyncRequestHeader.Limit;
            add.Click += (_, _) => Run(() => ShowEditor(origin, null));
            body.Children.Add(add);
            if (focusPosition.HasValue)
            {
                (focus ?? add).Focus(FocusState.Programmatic);
            }
        }

        void ShowEditor(string origin, int? position)
        {
            var name = Field("Name");
            var value = new PasswordBox
            {
                PlaceholderText = "Value",
                PasswordRevealMode = PasswordRevealMode.Hidden,
                FontFamily = Theme.Sans,
                FontSize = TypeScale.Input,
                Height = Metrics.RowHeight,
                Background = Theme.Group,
            };
            AutomationProperties.SetName(value, "Value");
            value.Unloaded += (_, _) => value.Password = "";
            if (position is int current)
            {
                var header = _host.LoadSyncHeaders(origin)[current];
                name.Text = header.Name;
                value.Password = header.Value;
            }

            var save = Widgets.Quiet("Save");
            save.Click += (_, _) => Run(() =>
            {
                var updated = _host.LoadSyncHeaders(origin).ToList();
                var header = new SyncRequestHeader(name.Text, value.Password);
                if (position is int editing)
                {
                    updated[editing] = header;
                }
                else
                {
                    updated.Add(header);
                }

                _host.SaveSyncHeaders(origin, updated);
                value.Password = "";
                ShowList(position ?? updated.Count - 1);
            });
            var cancel = Widgets.Quiet("Cancel");
            cancel.Click += (_, _) => Run(() => ShowList(position ?? SyncRequestHeader.Limit));
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
            actions.Children.Add(save);
            actions.Children.Add(cancel);
            body.Children.Clear();
            body.Children.Add(name);
            body.Children.Add(value);
            body.Children.Add(actions);
            name.Focus(FocusState.Programmatic);
        }

        var note = Widgets.Text("Sent with every request to this server.", TypeScale.Control, secondary: true);
        note.TextWrapping = TextWrapping.Wrap;
        var content = new StackPanel { Spacing = Space.Md };
        content.Children.Add(body);
        content.Children.Add(note);
        content.Children.Add(error);
        section.Content = content;
        section.Expanding += (_, _) => Run(() => ShowList());
        section.Collapsed += (_, _) => body.Children.Clear();
        return section;
    }

    private UIElement About()
    {
        var stack = new StackPanel { Spacing = Space.Md };
        stack.Children.Add(Widgets.Wordmark(TypeScale.Display));
        stack.Children.Add(Widgets.Text($"Version {AppVersion()} · Windows", TypeScale.Input, secondary: true));

        var privacy = Widgets.Quiet("Privacy policy");
        privacy.Click += (_, _) => _host.OpenUrl(PrivacyPolicyUrl);
        stack.Children.Add(Row("Privacy", privacy));

        var support = Widgets.Quiet("Report an issue");
        support.Click += (_, _) => _host.OpenUrl(SupportUrl);
        stack.Children.Add(Row("Support", support));
        return stack;
    }

    private static string AppVersion()
    {
        var assembly = typeof(Host).Assembly;
        var info = assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        if (!string.IsNullOrWhiteSpace(info))
        {
            var plus = info.IndexOf('+', StringComparison.Ordinal);
            return plus > 0 ? info[..plus] : info;
        }

        var version = assembly.GetName().Version;
        return version is null ? "0.0.0" : $"{version.Major}.{version.Minor}.{version.Build}";
    }

    private async Task<bool> ConfirmDestructiveAsync(string title, string message, string confirmLabel)
    {
        if (_dialogOpen || _window.Content?.XamlRoot is not XamlRoot root)
        {
            return false;
        }

        _dialogOpen = true;
        try
        {
            var body = new TextBlock
            {
                Text = message,
                FontFamily = Theme.Sans,
                FontSize = TypeScale.Input,
                TextWrapping = TextWrapping.Wrap,
            };
            var dialog = new ContentDialog
            {
                Title = title,
                Content = body,
                PrimaryButtonText = confirmLabel,
                CloseButtonText = "Cancel",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
                XamlRoot = root,
            };
            var result = await dialog.ShowAsync();
            return result == ContentDialogResult.Primary;
        }
        finally
        {
            _dialogOpen = false;
        }
    }

    private static void FlashCopied(Button button)
    {
        var original = button.Tag as string ?? (button.Content is TextBlock tb && tb.Text != "Copied" ? tb.Text : "Copy");
        button.Tag = original;
        button.Content = Widgets.Text("Copied", TypeScale.Input);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            button.Content = Widgets.Text(original, TypeScale.Input);
        };
        timer.Start();
    }

    private UIElement KeyButton(string title, string gesture, string which)
    {
        var button = Widgets.Quiet(_arm == which ? "Press a key" : gesture);
        button.Click += (_, _) =>
        {
            _arm = which;
            RefreshSettingsContent(activate: false);
        };
        return Row(title, button);
    }

    private static UIElement ToggleRow(string title, bool value, Action<bool> apply)
    {
        var toggle = new ToggleSwitch { IsOn = value, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(toggle, title);
        toggle.Toggled += (_, _) => apply(toggle.IsOn);
        return Row(title, toggle);
    }

    private static Grid Row(string title, FrameworkElement control)
    {
        var grid = new Grid { Height = Metrics.RowHeight };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var label = Widgets.Text(title, TypeScale.Input);
        label.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(label);
        control.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
        return grid;
    }

    private static TextBox Field(string name)
    {
        var box = new TextBox
        {
            PlaceholderText = name,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
            Height = Metrics.RowHeight,
            Background = Theme.Group,
        };
        AutomationProperties.SetName(box, name);
        return box;
    }

    private static bool Matches(Block block, string query) =>
        block.Place.Contains(query, StringComparison.OrdinalIgnoreCase)
        || block.Title.Contains(query, StringComparison.OrdinalIgnoreCase)
        || block.Keywords.Any(keyword => keyword.Contains(query, StringComparison.OrdinalIgnoreCase));

    private ContentControl Frame(UIElement child)
    {
        var frame = new ContentControl
        {
            Background = Theme.Transparent,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Content = child,
            IsTabStop = true,
            Padding = new Thickness(0),
            BorderThickness = new Thickness(0),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
        };
        frame.PreviewKeyDown += (_, args) => OnKey(args);
        return frame;
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.C && KeyState.Control() && _copyRecoveryKeyAction is Action copyRecovery)
        {
            var focused = _window.Content?.XamlRoot is XamlRoot xamlRoot
                ? FocusManager.GetFocusedElement(xamlRoot)
                : null;
            if (focused is not TextBox { SelectionLength: > 0 })
            {
                args.Handled = true;
                copyRecovery();
                return;
            }
        }

        if (args.Key == VirtualKey.Z && KeyState.Control() && _host.HasPendingUndo)
        {
            var focused = _window.Content?.XamlRoot is XamlRoot xamlRoot
                ? FocusManager.GetFocusedElement(xamlRoot)
                : null;
            if (focused is not (TextBox or PasswordBox))
            {
                args.Handled = true;
                _host.Undo();
                return;
            }
        }

        if (_arm is null || args.Key is VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows)
        {
            return;
        }

        args.Handled = true;
        var which = _arm;
        _arm = null;
        if (args.Key != VirtualKey.Escape)
        {
            var gesture = HotkeyGesture.FromKey(args.Key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
            if (gesture is not null)
            {
                if (which == "launcher")
                {
                    _host.SetLauncherKey(gesture);
                }
                else
                {
                    _host.SetClipboardKey(gesture);
                }
            }
        }

        if (_place.Length == 0)
        {
            _window.Content = Welcome();
        }
        else
        {
            RefreshSettingsContent(activate: false);
        }
    }

    private static PathGeometry TickMark()
    {
        var figure = new PathFigure { StartPoint = new Point(3, 8), IsClosed = false };
        figure.Segments.Add(new LineSegment { Point = new Point(7, 12) });
        figure.Segments.Add(new LineSegment { Point = new Point(15, 4) });
        var geometry = new PathGeometry();
        geometry.Figures.Add(figure);
        return geometry;
    }

    private sealed class Block(string place, string title, string[] keywords, Func<UIElement> build)
    {
        public string Place { get; } = place;
        public string Title { get; } = title;
        public string[] Keywords { get; } = keywords;
        public Func<UIElement> Build { get; } = build;
    }
}
