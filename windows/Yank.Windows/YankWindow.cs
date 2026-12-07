// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.Data.Sqlite;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Yank.Windows;

internal sealed class YankWindow
{
    private const string PasteLinkName = "Link the other device shows";
    private const double TitleBarHeight = 32;
    private const double PagePadding = 32;
    private const double SidebarInset = 10;
    private const double DeviceRowHeight = 48;
    private const double DeviceIconWidth = 32;
    private const double DeviceIconSize = 20;
    private const double SidebarIconSize = 16;
    private const double QrSize = 168;
    private const double ExplainWidth = 320;
    private const double SpinnerSize = 14;
    private const double ControlWidth = 160;
    private const double ServerFieldWidth = 240;
    private const double ExcludedDialogWidth = 320;
    private const double TryItHeight = 64;
    private const double WelcomeInset = 48;
    private const int RecoveryGroupsPerLine = 3;
    private const string ThisDeviceLabel = "This PC";
    private const string ProgramField = "Program";
    private const string MacGlyph = "";
    private const string PhoneGlyph = "";
    private const string BrowserGlyph = "";
    private const string ComputerGlyph = "";

    private enum Place
    {
        General,
        History,
        Devices,
        Commands,
    }

    private enum SyncMode
    {
        Create,
        Join,
        Recover,
    }

    private const string UpToDate = "Up to date";
    private static readonly TimeSpan DeviceReachableWindow = TimeSpan.FromHours(24);

    private sealed record DeviceRow(string Id, string Name, string Detail, string Glyph, bool IsThisDevice, bool CanRemove);

    private static readonly (Place Place, string Label, string Glyph)[] Places =
    [
        (Place.General, "General", ""),
        (Place.History, "History", ""),
        (Place.Devices, "Devices", ""),
        (Place.Commands, "Commands", ""),
    ];

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank settings" };
    private readonly Dictionary<Place, Button> _sidebarButtons = [];
    private readonly DispatcherTimer _countdownTimer = new() { Interval = TimeSpan.FromSeconds(1) };

    private ContentControl? _settingsFrame;
    private ScrollViewer? _scroll;
    private Place? _place = Place.General;
    private bool _filling;
    private bool _dialogOpen;
    private bool _arming;
    private bool _connecting;
    private TextBox? _tryBox;
    private TextBlock? _offerStatusBlock;
    private TextBlock? _countdownBlock;
    private StackPanel? _deviceList;
    private string _deviceKey = "";
    private string _lastStructureKey = "";
    private string _tryText = "";
    private SyncMode _syncMode = SyncMode.Create;
    private string _syncServer = "";
    private string _syncSecret = "";
    private string _webClientDraft = "";
    private string _webClientError = "";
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
        _place = null;
        _arming = false;
        _lastStructureKey = "";
        _offerRenderedExpired = false;
        _copyRecoveryKeyAction = null;
        _countdownTimer.Stop();
        ShowWelcomePage();
        Chrome.PlaceCentered(_window, Metrics.WelcomeWidth, Metrics.WelcomeHeight, 0.5);
        _window.Activate();
        FocusWelcome();
    }

    public void ShowSettings()
    {
        _place ??= Place.General;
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

        if (_place is null)
        {
            var welcomeKey = string.Join('|', _host.PanelKey.Text, _host.PanelRegistered ? "1" : "0", _arming ? "1" : "0");
            if (!string.Equals(welcomeKey, _lastStructureKey, StringComparison.Ordinal))
            {
                _lastStructureKey = welcomeKey;
                ShowWelcomePage();
                FocusWelcome();
            }

            return;
        }

        if (_offerStatusBlock is not null)
        {
            _offerStatusBlock.Text = _host.OfferStatus;
        }

        if (_host.EmailKeysToShow is { } emailKeys && !_dialogOpen)
        {
            _ = ShowEmailKeysAsync(emailKeys);
        }

        var nextKey = SettingsStructureKey();
        if (string.Equals(nextKey, _lastStructureKey, StringComparison.Ordinal))
        {
            RefreshDeviceList();
            return;
        }

        RefreshSettingsContent(activate: false);
    }

    private void ShowWelcomePage()
    {
        _lastStructureKey = string.Join('|', _host.PanelKey.Text, _host.PanelRegistered ? "1" : "0", _arming ? "1" : "0");
        _window.Content = Welcome();
    }

    private void FocusWelcome()
    {
        if (_arming)
        {
            (_window.Content as Control)?.Focus(FocusState.Programmatic);
        }
        else
        {
            _tryBox?.Focus(FocusState.Programmatic);
        }
    }

    private void EnsureSettingsShell()
    {
        if (_settingsFrame is not null && ReferenceEquals(_window.Content, _settingsFrame))
        {
            return;
        }

        if (_settingsFrame is null)
        {
            _scroll = new ScrollViewer { Padding = new Thickness(0, 0, PagePadding, 0) };

            var sidebar = new StackPanel
            {
                Width = Metrics.SidebarWidth,
                Padding = new Thickness(SidebarInset, Space.Sm, SidebarInset, SidebarInset),
                Spacing = Space.Xxs,
            };
            _sidebarButtons.Clear();
            foreach (var (place, label, glyph) in Places)
            {
                var target = place;
                var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
                content.Children.Add(new TextBlock
                {
                    Text = glyph,
                    FontFamily = Theme.Icons,
                    FontSize = SidebarIconSize,
                    Foreground = Theme.Secondary,
                    VerticalAlignment = VerticalAlignment.Center,
                });
                content.Children.Add(Widgets.Text(label, TypeScale.Input, semibold: false));
                var button = new Button
                {
                    Content = content,
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left,
                    Height = Metrics.ControlHeight,
                    CornerRadius = new CornerRadius(Radius.Xs),
                    BorderThickness = new Thickness(0),
                };
                AutomationProperties.SetName(button, label);
                button.Click += (_, _) =>
                {
                    _place = target;
                    _connecting = false;
                    _arming = false;
                    RefreshSettingsContent(activate: false);
                };
                _sidebarButtons[place] = button;
                sidebar.Children.Add(button);
            }

            var title = Widgets.Text("Yank settings", TypeScale.Control);
            title.Margin = new Thickness(Space.Xl, 0, 0, 0);
            title.IsHitTestVisible = false;

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(TitleBarHeight) });
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Metrics.SidebarWidth) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumnSpan(title, 2);
            grid.Children.Add(title);
            Grid.SetRow(sidebar, 1);
            grid.Children.Add(sidebar);
            Grid.SetRow(_scroll, 1);
            Grid.SetColumn(_scroll, 1);
            grid.Children.Add(_scroll);

            _settingsFrame = Frame(grid);
        }

        _window.Content = _settingsFrame;
    }

    private void RefreshSettingsContent(bool activate)
    {
        EnsureSettingsShell();
        _filling = true;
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
        foreach (var (place, button) in _sidebarButtons)
        {
            var active = place == _place;
            button.Background = active ? Theme.Selection : Theme.Transparent;
            if (button.Content is StackPanel { Children.Count: 2 } content && content.Children[1] is TextBlock label)
            {
                label.FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
            }

            AutomationProperties.SetItemStatus(button, active ? "Selected" : "");
        }
    }

    private void FillSettingsContent()
    {
        if (_scroll is null)
        {
            return;
        }

        var page = _place switch
        {
            Place.History => HistoryPage(),
            Place.Devices => DevicesPage(),
            Place.Commands => CommandsPage(),
            _ => GeneralPage(),
        };
        page.Margin = new Thickness(PagePadding, Space.Xl, 0, PagePadding);
        _scroll.Content = page;
    }

    private void UpdateCountdownTimer()
    {
        var expiresAt = _host.OfferCode.Length > 0 && _host.OfferExpiresAt > 0
            ? _host.OfferExpiresAt
            : (_host.JoinConfirmation.Length > 0 || _host.JoinPairingTwo) && _host.JoinExpiresAt > 0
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
        else if ((_host.JoinConfirmation.Length > 0 || _host.JoinPairingTwo) && _host.JoinExpiresAt > 0)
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
        _place?.ToString() ?? "",
        Theme.Dark ? "1" : "0",
        _host.StartWithWindows ? "1" : "0",
        _host.ShowInTray ? "1" : "0",
        _host.Paused ? "1" : "0",
        _host.ForgetSecrets ? "1" : "0",
        _host.EmailOn ? "1" : "0",
        _host.EmailBusy ? "1" : "0",
        _host.RetentionDays.ToString(CultureInfo.InvariantCulture),
        _host.PanelKey.Text,
        _arming ? "1" : "0",
        _connecting ? "1" : "0",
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
        _host.OfferPairingTwo ? "1" : "0",
        _host.OfferScanned ? "1" : "0",
        _host.OfferDigits,
        string.Join(',', _host.OfferGuests),
        _host.JoinConfirmation,
        _host.JoinPairingTwo ? "1" : "0",
        _host.JoinDigits,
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

        var devices = DeviceRows();
        var key = DeviceKey(devices);
        if (!string.Equals(key, _deviceKey, StringComparison.Ordinal))
        {
            FillDeviceList(_deviceList, devices, key);
        }
    }

    private List<DeviceRow> DeviceRows()
    {
        if (_host.ListedDevices() is { } listed)
        {
            return listed
                .Select(device => new DeviceRow(device.Id, device.Name, DeviceStatus(device), GlyphFor(device.Platform), device.IsThisDevice, device.CanRemove))
                .ToList();
        }

        var paired = _host.PairedDevices();
        var thisDevice = paired.FirstOrDefault(device => device.IsThisDevice);
        var rows = new List<DeviceRow>
        {
            new(
                "",
                thisDevice?.Name ?? Environment.MachineName,
                _host.HasAccount ? _host.SyncStatus : "Clips stay on this PC",
                GlyphFor(thisDevice?.Platform ?? "windows"),
                IsThisDevice: true,
                CanRemove: false),
        };
        foreach (var device in paired.Where(device => !device.IsThisDevice))
        {
            rows.Add(new DeviceRow("", device.Name, SyncDeviceRecord.PlatformLabel(device.Platform), GlyphFor(device.Platform), IsThisDevice: false, CanRemove: false));
        }

        return rows;
    }

    private static string DeviceStatus(ListedDevice device)
    {
        if (device.NeedsPairAgain)
        {
            return "Needs to pair again";
        }

        if (device.IsThisDevice)
        {
            return UpToDate;
        }

        if (device.LastSeenAt <= 0)
        {
            return SyncDeviceRecord.PlatformLabel(device.Platform);
        }

        var seen = DateTimeOffset.FromUnixTimeSeconds(device.LastSeenAt);
        return DateTimeOffset.UtcNow - seen <= DeviceReachableWindow
            ? UpToDate
            : "Can’t reach it since " + seen.LocalDateTime.ToString("d MMM", CultureInfo.CurrentCulture);
    }

    private static string GlyphFor(string platform) => platform switch
    {
        "macOS" => MacGlyph,
        "iOS" or "android" => PhoneGlyph,
        "web" => BrowserGlyph,
        _ => ComputerGlyph,
    };

    private void FillDeviceList(StackPanel list, List<DeviceRow> devices, string key)
    {
        _deviceKey = key;
        list.Children.Clear();
        foreach (var device in devices)
        {
            list.Children.Add(DeviceLine(device));
        }
    }

    private static string DeviceKey(List<DeviceRow> devices) =>
        string.Join('\n', devices.Select(device => string.Join('\u001f', device.Id, device.Name, device.Detail, device.Glyph, device.CanRemove ? "1" : "0")));

    private Border DeviceLine(DeviceRow device)
    {
        var grid = new Grid { MinHeight = DeviceRowHeight };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(DeviceIconWidth) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(new TextBlock
        {
            Text = device.Glyph,
            FontFamily = Theme.Icons,
            FontSize = DeviceIconSize,
            Foreground = Theme.Secondary,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Spacing = Space.Xxs };
        text.Children.Add(Widgets.Text(device.Name, TypeScale.Input));
        text.Children.Add(Widgets.Text(device.Detail, TypeScale.Caption, secondary: true));
        Grid.SetColumn(text, 1);
        grid.Children.Add(text);
        if (device.IsThisDevice)
        {
            var label = Widgets.Text(ThisDeviceLabel, TypeScale.Input, secondary: true);
            Grid.SetColumn(label, 2);
            grid.Children.Add(label);
        }

        if (device.CanRemove)
        {
            var remove = Widgets.Quiet("Remove");
            AutomationProperties.SetName(remove, $"Remove {device.Name}");
            remove.IsEnabled = !_host.SyncBusy;
            remove.Click += async (_, _) =>
            {
                var warning = _host.RemovalMakesRecoveryKey ? "\nYank also makes your recovery key. Save it when it appears." : "";
                var pairAgain = _host.DevicesToPairAgain(device.Id);
                var pairAgainLine = pairAgain.Count == 0 ? "" : $"\n{Host.JoinNames(pairAgain)} will need to pair again.";
                if (await ConfirmDestructiveAsync($"Remove {device.Name}?", "It stops syncing. Your other devices keep working." + warning + pairAgainLine, "Remove"))
                {
                    _host.RemoveDevice(device.Id, device.Name);
                }
            };
            Grid.SetColumn(remove, 2);
            grid.Children.Add(remove);
        }

        var line = Ruled(grid);
        AutomationProperties.SetName(line, device.IsThisDevice ? $"{device.Name}, {ThisDeviceLabel}, {device.Detail}" : $"{device.Name}, {device.Detail}");
        return line;
    }

    private UIElement Welcome()
    {
        var heading = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg, VerticalAlignment = VerticalAlignment.Center };
        heading.Children.Add(Widgets.Text("Yank opens with", TypeScale.Display, semibold: true));
        heading.Children.Add(Widgets.Caps(_host.PanelKey.Text));

        var change = Widgets.Quiet(_arming ? "Press a key…" : "Change key…");
        AutomationProperties.SetName(change, $"Change Yank key, currently {_host.PanelKey.Text}");
        change.Click += (_, _) =>
        {
            _arming = true;
            ShowWelcomePage();
            FocusWelcome();
        };

        var content = new StackPanel
        {
            Padding = new Thickness(WelcomeInset, TitleBarHeight + Space.Md, WelcomeInset, 0),
            Spacing = Space.Lg,
        };
        content.Children.Add(heading);
        content.Children.Add(change);
        if (!_host.PanelRegistered)
        {
            content.Children.Add(PanelKeyWarning());
        }

        var tryIt = new StackPanel { Spacing = Space.Sm, Margin = new Thickness(0, Space.Xl, 0, 0) };
        var instruction = Widgets.Text($"Try it: copy this line, press {_host.PanelKey.Text}, then ↵", TypeScale.Caption, secondary: true, semibold: true);
        instruction.TextWrapping = TextWrapping.Wrap;
        tryIt.Children.Add(instruction);
        var line = Widgets.Text("Lunch at 12:30 by the canal?", TypeScale.Input);
        line.IsTextSelectionEnabled = true;
        tryIt.Children.Add(line);
        _tryBox = new TextBox
        {
            Text = _tryText,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Height = TryItHeight,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
        };
        AutomationProperties.SetName(_tryBox, "Try it here");
        _tryBox.TextChanged += (_, _) => _tryText = _tryBox.Text;
        tryIt.Children.Add(_tryBox);
        content.Children.Add(tryIt);

        var done = Widgets.Primary("Done");
        done.HorizontalAlignment = HorizontalAlignment.Right;
        done.Margin = new Thickness(0, 0, Space.Xxxl, Space.Xxxl);
        done.Click += (_, _) => _host.FinishWelcome();

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.Children.Add(content);
        Grid.SetRow(done, 1);
        root.Children.Add(done);
        return Frame(root);
    }

    private UIElement PanelKeyWarning()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        var warning = Widgets.Text($"Windows uses {_host.PanelKey.Text}.", TypeScale.Control);
        warning.Foreground = Theme.Danger;
        row.Children.Add(warning);
        if (_host.PanelKey.Text == HotkeyGesture.PanelDefault.Text)
        {
            var alternate = Widgets.Quiet($"Use {HotkeyGesture.AlternatePanel.Text}");
            alternate.Click += (_, _) =>
            {
                if (_host.SetPanelKey(HotkeyGesture.AlternatePanel))
                {
                    ShowWelcomePage();
                    FocusWelcome();
                }
            };
            row.Children.Add(alternate);
        }

        return row;
    }

    private StackPanel GeneralPage()
    {
        var page = new StackPanel { Spacing = Space.Xxxl };
        page.Children.Add(PageHeader("General"));
        var rows = new List<UIElement>
        {
            KeyRow(),
            ToggleRow("Open at login", _host.StartWithWindows, _host.SetStartWithWindows),
            ToggleRow("Show in tray", _host.ShowInTray, _host.SetShowInTray),
            ToggleRow("Require Windows Hello", _host.Lock.IsEnabled, value =>
            {
                if (value != _host.Lock.IsEnabled)
                {
                    _ = _host.SetAppLockEnabledAsync(value, Chrome.Handle(_window));
                }
            }),
        };
        if (_host.Lock.IsEnabled)
        {
            rows.Add(LockTimeoutRow());
        }

        page.Children.Add(Form(rows));
        return page;
    }

    private UIElement KeyRow()
    {
        var button = new Button
        {
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Xs),
            Padding = new Thickness(Space.Md, Space.Xs, Space.Md, Space.Xs),
            Content = _arming ? Widgets.Text("Press a key…", TypeScale.Input, secondary: true) : Widgets.Caps(_host.PanelKey.Text),
        };
        AutomationProperties.SetName(button, $"Change Yank key, currently {_host.PanelKey.Text}");
        button.Click += (_, _) =>
        {
            _arming = true;
            RefreshSettingsContent(activate: false);
        };
        return Row("Yank key", button);
    }

    private UIElement LockTimeoutRow()
    {
        var index = Array.IndexOf(AppLockTimeoutMeta.All, _host.Lock.Timeout);
        var box = new ComboBox
        {
            Width = ControlWidth,
            SelectedIndex = index >= 0 ? index : Array.IndexOf(AppLockTimeoutMeta.All, AppLockTimeoutMeta.Default),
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

    private StackPanel HistoryPage()
    {
        var page = new StackPanel { Spacing = Space.Xxxl };
        page.Children.Add(PageHeader("History"));
        var rows = new List<UIElement>
        {
            RetentionRow(),
            ToggleRow("Forget passwords and one-time codes", _host.ForgetSecrets, _host.SetForgetSecrets),
            NeverKeepRow(),
            ToggleRow("Pause", _host.Paused, value =>
            {
                if (value != _host.Paused)
                {
                    _host.TogglePause();
                }
            }),
        };
        page.Children.Add(Form(rows));

        var clear = Widgets.Quiet("Clear history…");
        clear.Click += async (_, _) =>
        {
            var body = _host.HasAccount
                ? "This permanently deletes all clips on this computer and your synced devices."
                : "This permanently deletes all clips on this computer.";
            if (await ConfirmDestructiveAsync("Clear history?", body, "Clear history"))
            {
                _host.ClearClipboardHistory();
            }
        };
        page.Children.Add(clear);
        return page;
    }

    private static string RetentionLabel(int days) => days switch
    {
        7 => "1 week",
        30 => "1 month",
        90 => "3 months",
        365 => "1 year",
        _ => "Forever",
    };

    private UIElement RetentionRow()
    {
        var options = Host.RetentionChoices;
        var box = new ComboBox { Width = ControlWidth, SelectedIndex = Math.Max(0, IndexOf(options, _host.RetentionDays)) };
        AutomationProperties.SetName(box, "Keep clips for");
        foreach (var days in options)
        {
            box.Items.Add(RetentionLabel(days));
        }

        var suppressing = false;
        box.SelectionChanged += async (_, _) =>
        {
            if (suppressing || box.SelectedIndex < 0 || box.SelectedIndex >= options.Count)
            {
                return;
            }

            var nextDays = options[box.SelectedIndex];
            var previousDays = _host.RetentionDays;
            if (nextDays == previousDays)
            {
                return;
            }

            var shorter = nextDays > 0 && (previousDays == 0 || nextDays < previousDays);
            var affected = shorter ? _host.CountOlderClips(nextDays) : 0;
            if (affected == 0)
            {
                _host.SetRetentionDays(nextDays);
                return;
            }

            var noun = affected == 1 ? "clip" : "clips";
            var scope = _host.HasAccount ? "on this computer and your synced devices" : "on this computer";
            var confirmed = await ConfirmDestructiveAsync(
                "Keep clips for " + RetentionLabel(nextDays) + "?",
                $"This permanently deletes {affected} older {noun} {scope}.",
                "Delete clips");
            if (confirmed)
            {
                _host.SetRetentionDays(nextDays);
            }
            else
            {
                suppressing = true;
                box.SelectedIndex = Math.Max(0, IndexOf(options, previousDays));
                suppressing = false;
            }
        };
        return Row("Keep clips for", box);
    }

    private static int IndexOf(IReadOnlyList<int> options, int value)
    {
        for (var index = 0; index < options.Count; index++)
        {
            if (options[index] == value)
            {
                return index;
            }
        }

        return -1;
    }

    private UIElement NeverKeepRow()
    {
        var names = Widgets.Text(string.Join(", ", _host.Excluded()), TypeScale.Input, secondary: true);
        names.MaxWidth = ExplainWidth;
        var edit = Widgets.Quiet("Edit…");
        edit.Click += async (_, _) => await EditExcludedAsync();
        var right = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
        right.Children.Add(names);
        right.Children.Add(edit);
        return Row("Never keep from", right);
    }

    private async Task EditExcludedAsync()
    {
        if (_dialogOpen || _window.Content?.XamlRoot is not XamlRoot root)
        {
            return;
        }

        _dialogOpen = true;
        try
        {
            var list = new StackPanel { Spacing = Space.Xs };
            void Rebuild()
            {
                list.Children.Clear();
                foreach (var name in _host.Excluded())
                {
                    var program = name;
                    var remove = Widgets.Quiet("Remove");
                    AutomationProperties.SetName(remove, "Remove " + program);
                    remove.Click += (_, _) =>
                    {
                        _host.RemoveExcluded(program);
                        Rebuild();
                    };
                    list.Children.Add(Row(program, remove));
                }
            }

            var add = Field(ProgramField);
            add.KeyDown += (_, args) =>
            {
                if (args.Key == VirtualKey.Enter)
                {
                    args.Handled = true;
                    _host.AddExcluded(add.Text);
                    add.Text = "";
                    Rebuild();
                }
            };
            Rebuild();
            var body = new StackPanel { Spacing = Space.Md, MinWidth = ExcludedDialogWidth };
            body.Children.Add(add);
            body.Children.Add(list);
            var dialog = new ContentDialog
            {
                Title = "Never keep from",
                Content = body,
                CloseButtonText = "Done",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
                XamlRoot = root,
            };
            await dialog.ShowAsync();
        }
        finally
        {
            _dialogOpen = false;
        }
    }

    private StackPanel CommandsPage()
    {
        var page = new StackPanel { Spacing = Space.Xxxl };
        page.Children.Add(PageHeader("Commands"));
        var rows = new List<UIElement>();
        foreach (var command in CommandCatalog.Searchable.Where(item => item.Id is not (CommandCatalog.SettingsId or CommandCatalog.PauseId)))
        {
            var id = command.Id;
            var run = Widgets.Quiet("Run");
            AutomationProperties.SetName(run, "Run " + command.Title);
            run.Click += (_, _) => _host.Run(id);
            rows.Add(Row(command.Title, run));
        }

        page.Children.Add(Form(rows));
        return page;
    }

    private StackPanel DevicesPage()
    {
        var page = new StackPanel { Spacing = Space.Xxxl };
        if (_host.HasAccount)
        {
            _connecting = false;
        }

        if (_host.Lock.IsLocked)
        {
            page.Children.Add(PageHeader("Devices"));
            page.Children.Add(LockedCard());
            return page;
        }

        if (_host.RecoveryKey is string recovery)
        {
            page.Children.Add(PageHeader("Save your recovery key"));
            page.Children.Add(RecoveryCard(recovery));
            return page;
        }

        if (_host.JoinConfirmation.Length > 0 || _host.JoinPairingTwo)
        {
            page.Children.Add(PageHeader("Devices"));
            page.Children.Add(JoinCard());
            return page;
        }

        if (_host.OfferCode.Length > 0)
        {
            page.Children.Add(PageHeader("Add device"));
            page.Children.Add(OfferCard());
            return page;
        }

        if (_connecting)
        {
            page.Children.Add(PageHeader("Connect to your Yank server"));
            page.Children.Add(ConnectForm());
            return page;
        }

        var add = Widgets.Primary("Add device");
        add.Click += (_, _) =>
        {
            _pairingConfirmDraft = "";
            if (_host.HasAccount)
            {
                _host.BeginOffer(_host.Server);
            }
            else
            {
                _host.ClearSyncError();
                _connecting = true;
                RefreshSettingsContent(activate: false);
            }
        };
        page.Children.Add(PageHeader("Devices", add));
        if (_host.SyncError.Length > 0)
        {
            page.Children.Add(ErrorText(_host.SyncError));
        }

        _deviceList = new StackPanel();
        var devices = DeviceRows();
        FillDeviceList(_deviceList, devices, DeviceKey(devices));
        page.Children.Add(_deviceList);
        if (_host.HasAccount)
        {
            page.Children.Add(AccountSection());
        }

        return page;
    }

    private UIElement AccountSection()
    {
        var section = new StackPanel { Spacing = Space.Lg };
        var sync = Widgets.Quiet(_host.IsSyncing ? "Syncing…" : "Sync now");
        sync.IsEnabled = !_host.IsSyncing;
        sync.Click += (_, _) => _host.SyncNow();

        if (_webClientDraft.Length == 0 && _host.WebClientAddress.Length > 0)
        {
            _webClientDraft = _host.WebClientAddress;
        }

        var webClient = Field("Web client address");
        webClient.PlaceholderText = "https://yank.example.com";
        webClient.Text = _webClientDraft;
        webClient.Width = ServerFieldWidth;
        webClient.TextChanged += (_, _) =>
        {
            _webClientDraft = webClient.Text;
            _webClientError = "";
        };
        var saveWebClient = Widgets.Quiet("Save");
        AutomationProperties.SetName(saveWebClient, "Save web client address");
        saveWebClient.Click += (_, _) =>
        {
            var error = _host.SetWebClientAddress(_webClientDraft);
            _webClientError = error ?? "";
            if (error is null)
            {
                _webClientDraft = _host.WebClientAddress;
            }

            RefreshSettingsContent(activate: false);
        };
        var webClientControls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        webClientControls.Children.Add(webClient);
        webClientControls.Children.Add(saveWebClient);

        var turnOff = Widgets.Quiet("Turn off…");
        AutomationProperties.SetName(turnOff, "Turn off sync on this PC");
        turnOff.Click += async (_, _) =>
        {
            var confirmed = await ConfirmDestructiveAsync(
                "Turn off sync?",
                "This PC leaves the account. Your clips stay on this PC. To sync again, add it with a pairing code or your recovery key.",
                "Turn off");
            if (confirmed)
            {
                _pairingConfirmDraft = "";
                _host.ForgetServer();
            }
        };

        var newRecovery = Widgets.Quiet("Make a new one…");
        AutomationProperties.SetName(newRecovery, "Make a new recovery key");
        newRecovery.IsEnabled = !_host.SyncBusy;
        newRecovery.Click += async (_, _) =>
        {
            if (await ConfirmDestructiveAsync("Make a new recovery key?", "The old one stops working. Yank shows the new one once.", "Make a new one"))
            {
                _host.MakeNewRecoveryKey();
            }
        };

        section.Children.Add(Form(new List<UIElement>
        {
            Row("Server", Widgets.Text(_host.Server, TypeScale.Input, secondary: true)),
            Row("Sync", sync),
            Row("Recovery key", RecoveryControls(newRecovery)),
            EmailRow(),
            Row("Web client address", webClientControls),
        }));
        if (_webClientError.Length > 0)
        {
            section.Children.Add(ErrorText(_webClientError));
        }

        section.Children.Add(HeadersSection(() => _host.Server));
        section.Children.Add(Form(new List<UIElement> { Row("Sync on this PC", turnOff) }));
        return section;
    }

    private UIElement LockedCard()
    {
        var recoveryPending = _host.RecoveryKey is not null;
        var stack = new StackPanel { Spacing = Space.Md };
        stack.Children.Add(Widgets.Text(recoveryPending ? "Unlock to view recovery key" : "Unlock to change devices", TypeScale.Input, semibold: true));
        if (_host.Lock.ErrorMessage is string error && error.Length > 0)
        {
            stack.Children.Add(ErrorText(error));
        }

        var reason = recoveryPending ? "Unlock Yank to view your recovery key" : "Unlock Yank to change devices";
        var unlock = Widgets.Primary(_host.Lock.IsAuthenticating ? "Unlocking…" : "Unlock");
        unlock.IsEnabled = !_host.Lock.IsAuthenticating;
        unlock.Click += (_, _) => _ = _host.Lock.UnlockAsync(Chrome.Handle(_window), reason);
        stack.Children.Add(unlock);
        return stack;
    }

    private UIElement RecoveryControls(Button newRecovery)
    {
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        controls.Children.Add(new TextBlock
        {
            Text = _host.RecoveryStatus,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
            Foreground = Theme.Secondary,
            VerticalAlignment = VerticalAlignment.Center,
        });
        controls.Children.Add(newRecovery);
        return controls;
    }

    private UIElement RecoveryCard(string recovery)
    {
        var stack = new StackPanel { Spacing = Space.Lg };
        var explanation = Widgets.Text("It is the only way back if you lose every device. Yank shows it once.", TypeScale.Input);
        explanation.TextWrapping = TextWrapping.Wrap;
        stack.Children.Add(explanation);
        stack.Children.Add(new Border
        {
            Background = Theme.Surface,
            CornerRadius = new CornerRadius(Radius.Md),
            Padding = new Thickness(Space.Xl),
            Child = new TextBlock
            {
                Text = Widgets.FormatGroupedCode(recovery, RecoveryGroupsPerLine),
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Title,
                Foreground = Theme.Ink,
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = false,
            },
        });

        var copyError = ErrorText("Could not copy recovery key.");
        copyError.Visibility = Visibility.Collapsed;
        stack.Children.Add(copyError);

        var copy = Widgets.Quiet("Copy");
        void CopyRecoveryWithFeedback()
        {
            if (_host.CopyRecoveryKey())
            {
                copyError.Visibility = Visibility.Collapsed;
                FlashCopied(copy);
            }
            else
            {
                copyError.Visibility = Visibility.Visible;
            }
        }

        _copyRecoveryKeyAction = CopyRecoveryWithFeedback;
        copy.Click += (_, _) => CopyRecoveryWithFeedback();
        var actions = new Grid();
        actions.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actions.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        actions.Children.Add(copy);
        var hold = Widgets.HoldConfirm("Hold: I saved it", () => _host.RecoverySaved());
        Grid.SetColumn(hold, 1);
        actions.Children.Add(hold);
        stack.Children.Add(actions);
        stack.Children.Add(Widgets.Text("Copying keeps it out of your history.", TypeScale.Caption, secondary: true));
        return stack;
    }

    private static TextBlock DigitsBlock(string digits) => new()
    {
        Text = digits,
        FontFamily = Theme.Mono,
        FontSize = TypeScale.Stat,
        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
        Foreground = Theme.Ink,
        IsTextSelectionEnabled = false,
    };

    private UIElement JoinCard()
    {
        var stack = new StackPanel { Spacing = Space.Md };
        if (_host.JoinPairingTwo)
        {
            stack.Children.Add(Widgets.Text(
                _host.JoinDigits.Length == 0 ? "Waiting for the other device" : "Check that it shows the same number.",
                TypeScale.Input,
                secondary: true));
            if (_host.JoinDigits.Length > 0)
            {
                stack.Children.Add(DigitsBlock(_host.JoinDigitsText));
            }

            var (left, shown) = Widgets.FormatCountdown(_host.JoinExpiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            _countdownBlock = Widgets.Text(left == 0 ? "Expired" : $"Waiting · expires in {shown}", TypeScale.Control, secondary: true);
            stack.Children.Add(_countdownBlock);
            var stop = Widgets.Quiet("Cancel");
            stop.Click += (_, _) => _host.CancelPairing();
            stack.Children.Add(stop);
            return stack;
        }

        stack.Children.Add(Widgets.Text("Confirmation code", TypeScale.Control, secondary: true));
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        row.Children.Add(new TextBlock
        {
            Text = _host.JoinConfirmation,
            FontFamily = Theme.Mono,
            FontSize = TypeScale.Stat,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = Theme.Ink,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var copy = Widgets.Quiet("Copy");
        copy.Click += (_, _) =>
        {
            if (_host.CopyTextSafe(_host.JoinConfirmation, excludeFromHistory: true))
            {
                FlashCopied(copy);
            }
            else
            {
                _host.ShowHud("Could not copy confirmation code.", undo: false);
            }
        };
        row.Children.Add(copy);
        stack.Children.Add(row);

        var (remaining, formatted) = Widgets.FormatCountdown(_host.JoinExpiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        _countdownBlock = Widgets.Text(remaining == 0 ? "Expired" : $"Waiting · expires in {formatted}", TypeScale.Control, secondary: true);
        stack.Children.Add(_countdownBlock);

        var cancel = Widgets.Quiet("Cancel");
        cancel.Click += (_, _) => _host.CancelPairing();
        stack.Children.Add(cancel);
        return stack;
    }

    private UIElement OfferCard()
    {
        var (remaining, formatted) = Widgets.FormatCountdown(_host.OfferExpiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        var expired = remaining == 0 && !_host.OfferWaitingForDevice;
        _offerRenderedExpired = expired;
        var stack = new StackPanel { Spacing = Space.Xl };

        var showingDigits = _host.OfferPairingTwo && _host.OfferAwaitingConfirmation;
        if (!expired && !_host.OfferWaitingForDevice && !showingDigits && !_host.OfferScanned)
        {
            var scan = new Grid { ColumnSpacing = Space.Xxxl };
            scan.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            scan.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            scan.Children.Add(Widgets.QrCode(_host.OfferQrPayload, QrSize));

            var explain = new StackPanel { Spacing = Space.Lg, VerticalAlignment = VerticalAlignment.Center, MaxWidth = ExplainWidth };
            var instruction = Widgets.Text("Scan it with Yank on the other device, or open the link there.", TypeScale.Input);
            instruction.TextWrapping = TextWrapping.Wrap;
            explain.Children.Add(instruction);
            var copyLink = Widgets.Quiet("Copy link");
            copyLink.Click += (_, _) =>
            {
                if (_host.CopyTextSafe(_host.OfferQrPayload, excludeFromHistory: true))
                {
                    FlashCopied(copyLink);
                }
                else
                {
                    _host.ShowHud("Could not copy the link.", undo: false);
                }
            };
            explain.Children.Add(copyLink);
            explain.Children.Add(new TextBlock
            {
                Text = _host.OfferCode,
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Body,
                Foreground = Theme.Secondary,
                IsTextSelectionEnabled = true,
            });
            if (_host.OfferPairingTwo)
            {
                var paste = Field("Paste link");
                AutomationProperties.SetName(paste, PasteLinkName);
                paste.TextChanged += (_, _) =>
                {
                    if (paste.Text.Contains('#', StringComparison.Ordinal))
                    {
                        _host.BeginScannedOffer(paste.Text);
                    }
                };
                explain.Children.Add(paste);
            }

            Grid.SetColumn(explain, 1);
            scan.Children.Add(explain);
            stack.Children.Add(scan);
        }

        var status = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        if (!expired && !_host.OfferAwaitingConfirmation)
        {
            status.Children.Add(new ProgressRing { Width = SpinnerSize, Height = SpinnerSize, IsActive = true });
        }

        _offerStatusBlock = Widgets.Text(_host.OfferStatus, TypeScale.Input, secondary: true);
        _offerStatusBlock.TextWrapping = TextWrapping.Wrap;
        _countdownBlock = Widgets.Text(expired ? "Expired" : $"Expires in {formatted}", TypeScale.Input, secondary: true);
        status.Children.Add(_offerStatusBlock);
        status.Children.Add(_countdownBlock);
        stack.Children.Add(status);

        if (_host.SyncError.Length > 0)
        {
            stack.Children.Add(ErrorText(_host.SyncError));
        }

        if (!expired && _host.OfferPairingTwo && !_host.OfferAwaitingConfirmation)
        {
            var guests = _host.OfferGuests;
            for (var index = 0; index < guests.Count; index++)
            {
                var guest = Widgets.Quiet(guests[index]);
                AutomationProperties.SetName(guest, $"Add {guests[index]}");
                guest.IsEnabled = !_host.SyncBusy;
                var picked = index;
                guest.Click += (_, _) => _host.PickOfferGuest(picked);
                stack.Children.Add(guest);
            }
        }

        if (!expired && showingDigits)
        {
            stack.Children.Add(Widgets.Text($"Add “{_host.OfferGuestName}”?", TypeScale.Title, semibold: true));
            stack.Children.Add(Widgets.Text("Check that it shows the same number.", TypeScale.Input, secondary: true));
            stack.Children.Add(DigitsBlock(_host.OfferDigitsText));
        }

        if (!expired && _host.OfferAwaitingConfirmation && !_host.OfferPairingTwo)
        {
            var confirm = Field("Confirmation code");
            confirm.Text = _pairingConfirmDraft;
            confirm.TextChanged += (_, _) => _pairingConfirmDraft = confirm.Text;
            stack.Children.Add(confirm);
        }

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
        if (expired)
        {
            var newCode = Widgets.Primary("New code");
            newCode.Click += (_, _) =>
            {
                _pairingConfirmDraft = "";
                _host.BeginOffer(_host.Server);
            };
            actions.Children.Add(newCode);
        }
        else if (_host.OfferAwaitingConfirmation)
        {
            var pair = Widgets.Primary(_host.SyncBusy ? "Adding…" : "Add device");
            pair.IsEnabled = !_host.SyncBusy;
            pair.Click += (_, _) =>
            {
                if (_host.OfferPairingTwo)
                {
                    _host.ConfirmOfferGuest();
                }
                else
                {
                    _host.ApproveOffer(_pairingConfirmDraft);
                }
            };
            actions.Children.Add(pair);
        }

        var cancel = Widgets.Quiet(_host.OfferAwaitingConfirmation && !expired ? "Don’t add" : "Cancel");
        cancel.Click += (_, _) =>
        {
            _pairingConfirmDraft = "";
            _host.CancelPairing();
        };
        actions.Children.Add(cancel);
        stack.Children.Add(actions);
        return stack;
    }

    private UIElement ConnectForm()
    {
        var stack = new StackPanel { Spacing = Space.Lg };
        var methodBox = new ComboBox
        {
            Width = ControlWidth,
            SelectedIndex = (int)_syncMode,
            IsEnabled = !_host.SyncBusy,
        };
        AutomationProperties.SetName(methodBox, "Sync method");
        methodBox.Items.Add("New account");
        methodBox.Items.Add("Join with a code");
        methodBox.Items.Add("Use recovery key");
        stack.Children.Add(Form(new List<UIElement> { Row("Method", methodBox) }));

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
            Password = _syncSecret,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Input,
            Height = Metrics.RowHeight,
            Background = Theme.Group,
            IsEnabled = !_host.SyncBusy,
        };
        secretPassword.PasswordChanged += (_, _) => _syncSecret = secretPassword.Password;

        var pairingField = Field("Pairing code or link");
        pairingField.Text = _syncSecret;
        pairingField.IsEnabled = !_host.SyncBusy;
        pairingField.TextChanged += (_, _) => _syncSecret = pairingField.Text;

        var primary = Widgets.Primary("");
        primary.IsEnabled = !_host.SyncBusy;
        var back = Widgets.Quiet("Back");
        back.IsEnabled = !_host.SyncBusy;
        back.Click += (_, _) =>
        {
            _syncSecret = "";
            _host.ClearSyncError();
            _connecting = false;
            RefreshSettingsContent(activate: false);
        };

        var form = new StackPanel { Spacing = Space.Md };
        void ShowMode(SyncMode next)
        {
            _syncMode = next;
            headers.IsExpanded = false;
            form.Children.Clear();
            form.Children.Add(server);
            form.Children.Add(headers);
            if (next == SyncMode.Join)
            {
                pairingField.Text = _syncSecret;
                form.Children.Add(pairingField);
            }
            else
            {
                var label = next == SyncMode.Recover ? "Recovery key" : "Invite link";
                secretPassword.PlaceholderText = label;
                secretPassword.Password = _syncSecret;
                AutomationProperties.SetName(secretPassword, label);
                form.Children.Add(secretPassword);
                if (next != SyncMode.Recover)
                {
                    form.Children.Add(Widgets.Text("Whoever runs the server sends this link. It works once.", TypeScale.Control, secondary: true));
                }
            }

            if (_host.SyncError.Length > 0)
            {
                form.Children.Add(ErrorText(_host.SyncError));
            }

            var busy = _host.SyncBusy;
            var caption = Widgets.Text(
                next switch
                {
                    SyncMode.Join => busy ? "Joining…" : "Join",
                    SyncMode.Recover => busy ? "Recovering…" : "Use recovery key",
                    _ => busy ? "Creating account…" : "Create account",
                },
                TypeScale.Body,
                semibold: true);
            caption.Foreground = Theme.OnAmber;
            primary.Content = caption;
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
            buttons.Children.Add(back);
            buttons.Children.Add(primary);
            form.Children.Add(buttons);
        }

        methodBox.SelectionChanged += (_, _) =>
        {
            var next = (SyncMode)Math.Clamp(methodBox.SelectedIndex, 0, (int)SyncMode.Recover);
            if (next != _syncMode)
            {
                _syncSecret = "";
                _host.ClearSyncError();
                ShowMode(next);
            }
        };

        primary.Click += (_, _) =>
        {
            switch (_syncMode)
            {
                case SyncMode.Join:
                    _host.Join(_syncServer, _syncSecret);
                    break;
                case SyncMode.Recover:
                    _host.UseRecovery(_syncServer, _syncSecret);
                    break;
                default:
                    _host.CreateAccount(_syncServer, _syncSecret);
                    break;
            }
        };

        ShowMode(_syncMode);
        stack.Children.Add(form);
        return stack;
    }

    private static TextBlock ErrorText(string message)
    {
        var text = Widgets.Text(message, TypeScale.Control);
        text.Foreground = Theme.Danger;
        text.TextWrapping = TextWrapping.Wrap;
        return text;
    }

    private static Grid PageHeader(string title, Button? action = null)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var heading = Widgets.Text(title, TypeScale.Display, semibold: true);
        heading.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        grid.Children.Add(heading);
        if (action is not null)
        {
            Grid.SetColumn(action, 1);
            grid.Children.Add(action);
        }

        return grid;
    }

    private static Border Form(IEnumerable<UIElement> rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows)
        {
            stack.Children.Add(row);
        }

        return new Border
        {
            Child = stack,
            BorderBrush = Theme.Rule,
            BorderThickness = new Thickness(0, 1, 0, 0),
        };
    }

    private static Border Ruled(UIElement child) => new()
    {
        Child = child,
        BorderBrush = Theme.Rule,
        BorderThickness = new Thickness(0, 0, 0, 1),
    };

    private static Border Row(string title, FrameworkElement control)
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
        return Ruled(grid);
    }

    private static UIElement ToggleRow(string title, bool value, Action<bool> apply)
    {
        var toggle = new ToggleSwitch { IsOn = value, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(toggle, title);
        toggle.Toggled += (_, _) => apply(toggle.IsOn);
        return Row(title, toggle);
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

    private static void FlashCopied(Button button)
    {
        var original = button.Tag as string ?? (button.Content is TextBlock tb && tb.Text != "Copied" ? tb.Text : "Copy");
        button.Tag = original;
        button.Content = Widgets.Text("Copied", TypeScale.Body);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            button.Content = Widgets.Text(original, TypeScale.Body);
        };
        timer.Start();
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

    private UIElement EmailRow()
    {
        const string title = "Send to Yank by email";
        var toggle = new ToggleSwitch { IsOn = _host.EmailOn, IsEnabled = !_host.EmailBusy, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(toggle, title);
        toggle.Toggled += async (_, _) =>
        {
            if (toggle.IsOn == _host.EmailOn)
            {
                return;
            }

            if (toggle.IsOn)
            {
                _host.TurnOnEmail();
            }
            else if (await ConfirmDestructiveAsync("Turn off sending by email?", "The email address and the webhook address stop working straight away.", "Turn off"))
            {
                _host.TurnOffEmail();
            }

            if (!_host.EmailBusy)
            {
                RefreshSettingsContent(activate: false);
            }
        };
        return Row(title, toggle);
    }

    /// <summary>Shows the keys of the email switch once. They are not stored anywhere on this PC.</summary>
    private async Task ShowEmailKeysAsync(EmailKeys keys)
    {
        if (_dialogOpen || _window.Content?.XamlRoot is not XamlRoot root)
        {
            return;
        }

        _dialogOpen = true;
        try
        {
            var body = new StackPanel { Spacing = Space.Lg };
            body.Children.Add(Widgets.Text("Shown once. Save these before closing.", TypeScale.Input, secondary: true));
            body.Children.Add(CopyField("Email intake URL (POST message/rfc822)", keys.Address));
            body.Children.Add(CopyField("Email bearer token (YANK_EMAIL_TOKEN)", keys.EmailToken));
            body.Children.Add(CopyField("Webhook send key (YANK_SEND_KEY)", keys.SendKey));
            var dialog = new ContentDialog
            {
                Title = "Send to Yank by email",
                Content = body,
                PrimaryButtonText = "Done",
                DefaultButton = ContentDialogButton.Primary,
                RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
                XamlRoot = root,
            };
            await dialog.ShowAsync();
        }
        finally
        {
            _dialogOpen = false;
            _host.EmailKeysSeen();
        }
    }

    private UIElement CopyField(string label, string value)
    {
        var field = new Grid { ColumnSpacing = Space.Md };
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var box = new TextBox
        {
            Text = value,
            IsReadOnly = true,
            FontFamily = Theme.Mono,
            FontSize = TypeScale.Input,
            Height = Metrics.RowHeight,
            Background = Theme.Group,
        };
        AutomationProperties.SetName(box, label);
        field.Children.Add(box);
        var copy = Widgets.Quiet("Copy");
        AutomationProperties.SetName(copy, "Copy " + label);
        copy.Click += (_, _) =>
        {
            if (_host.CopyTextSafe(value, excludeFromHistory: true))
            {
                FlashCopied(copy);
            }
        };
        Grid.SetColumn(copy, 1);
        field.Children.Add(copy);
        var stack = new StackPanel { Spacing = Space.Xs };
        stack.Children.Add(Widgets.Text(label, TypeScale.Caption, secondary: true));
        stack.Children.Add(field);
        return stack;
    }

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

        if (!_arming || args.Key is VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows)
        {
            return;
        }

        args.Handled = true;
        _arming = false;
        if (args.Key != VirtualKey.Escape)
        {
            var gesture = HotkeyGesture.FromKey(args.Key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
            if (gesture is not null)
            {
                _host.SetPanelKey(gesture);
            }
        }

        if (_place is null)
        {
            ShowWelcomePage();
            FocusWelcome();
        }
        else
        {
            RefreshSettingsContent(activate: false);
        }
    }
}
