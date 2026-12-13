// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Yank.Windows;

internal sealed partial class YankWindow
{
    private const string PasteLinkName = "Link the other device shows";
    private const string ConnectFieldName = "Invite link";
    private const string CloudflareClientIdFieldName = "Cloudflare device client ID";
    private const double TitleBarHeight = 32;
    private const string TrailName = "Trail";
    private const string SidebarFooter = "Istanoz";
    private const double PagePadding = 32;
    private const double SidebarInset = 10;
    private const double SidebarRowInset = 14;
    private const double IdentityInsetTop = 24;
    private const double IdentityInsetBottom = 22;
    private const double IdentityInsetSide = 6;
    private const double IdentityNameSpacing = 4;
    private const double DeviceRowHeight = 48;
    private const double DeviceIconWidth = 32;
    private const double DeviceIconSize = 20;
    private const double SidebarIconSize = 16;
    private const double QrSize = 168;
    private const double ExplainWidth = 320;
    private const double SpinnerSize = 14;
    private const double ControlWidth = 160;
    private const double ExcludedDialogWidth = 320;
    private const double TryItHeight = 64;
    private const double WelcomeInset = 48;
    private const int RecoveryGroupsPerLine = 3;
    private const int DigestMinuteStep = 5;
    private const string ThisDeviceLabel = "This PC";
    private const string MoreGlyph = "\uE712";
    private const double RowMenuSize = 32;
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
    private TextBlock? _speechPercentBlock;
    private bool _editingWords;
    private readonly List<WordsEdit> _pendingEdits = [];
    private Place? _filledPlace;
    private string _scrollKey = "";
    private UIElement? _scrollTarget;
    private string _tryText = "";
    private string _connectText = "";
    private SyncProvider? _connectProvider;
    private string? _cloudflareClientIdDraft;
    private bool _cloudflareAdvancedOpen;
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
            if (_host.Quitting)
            {
                return;
            }

            args.Cancel = true;
            if (SaveOpenEdits())
            {
                Hide();
            }
            else
            {
                RevealEditError();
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

    /// <summary>Opens Settings on a page and scrolls to the part of it that <see cref="Anchored"/> marked with the key.</summary>
    private void ShowAt(Place place, string anchorKey)
    {
        _place = place;
        _connecting = false;
        _arming = false;
        _scrollKey = anchorKey;
        _scrollTarget = null;
        ShowSettings();
        _scroll?.UpdateLayout();
        _scrollTarget?.StartBringIntoView();
        _scrollKey = "";
        _scrollTarget = null;
    }

    private T Anchored<T>(string key, T element) where T : UIElement
    {
        if (key == _scrollKey)
        {
            _scrollTarget = element;
        }

        return element;
    }

    public bool IsVisible => _window.AppWindow.IsVisible;
    public nint WindowHandle => Chrome.Handle(_window);

    public void Hide()
    {
        SaveOpenEdits();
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

        if (_host.BrowserKeyToShow is { } browserKey && !_dialogOpen)
        {
            _ = ShowBrowserKeyAsync(browserKey);
        }

        if (_speechPercentBlock is not null)
        {
            _speechPercentBlock.Text = SpeechPercentText();
        }

        var nextKey = SettingsStructureKey();
        if (string.Equals(nextKey, _lastStructureKey, StringComparison.Ordinal))
        {
            RefreshDeviceList();
            return;
        }

        if (_editingWords)
        {
            return;
        }

        RefreshSettingsContent(activate: false);
    }

    /// <summary>Saves the word lists the person has typed into, so closing the window or leaving the page loses nothing. Returns false when a list cannot be saved; its error shows under its box.</summary>
    private bool SaveOpenEdits()
    {
        var allSaved = true;
        foreach (var edit in _pendingEdits.ToArray())
        {
            allSaved &= edit.Save();
        }

        return allSaved;
    }

    /// <summary>Brings the first word list that could not be saved into view with its error and puts the cursor in its box.</summary>
    private void RevealEditError()
    {
        foreach (var edit in _pendingEdits)
        {
            if (edit.Problem.Visibility == Visibility.Visible)
            {
                edit.Box.Focus(FocusState.Programmatic);
                edit.Problem.StartBringIntoView();
                return;
            }
        }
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
            var shadowReceiver = new Border { Background = Theme.Canvas };
            Widgets.CardShadow.Receivers.Add(shadowReceiver);

            var menu = new StackPanel { Spacing = Space.Xxs };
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
                    Foreground = Theme.OnGround,
                    VerticalAlignment = VerticalAlignment.Center,
                });
                content.Children.Add(Widgets.Text(label, TypeScale.Body));
                var button = new Button
                {
                    Content = content,
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left,
                    Height = Metrics.ButtonHeight,
                    Padding = new Thickness(SidebarRowInset, 0, SidebarRowInset, 0),
                    CornerRadius = new CornerRadius(Radius.Pill),
                    BorderThickness = new Thickness(0),
                };
                AutomationProperties.SetName(button, label);
                button.Click += (_, _) =>
                {
                    if (!SaveOpenEdits())
                    {
                        RevealEditError();
                        return;
                    }

                    _place = target;
                    _connecting = false;
                    _arming = false;
                    RefreshSettingsContent(activate: false);
                };
                _sidebarButtons[place] = button;
                menu.Children.Add(button);
            }

            var top = new StackPanel();
            top.Children.Add(Identity());
            top.Children.Add(menu);
            var footer = Widgets.Heading(SidebarFooter, TypeScale.Body, display: true);
            footer.Foreground = Theme.OnGroundMuted;
            footer.VerticalAlignment = VerticalAlignment.Bottom;
            footer.Margin = new Thickness(SidebarRowInset, 0, SidebarRowInset, Space.Sm);
            var sidebar = new Grid { Padding = new Thickness(SidebarInset, 0, SidebarInset, SidebarInset) };
            sidebar.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            sidebar.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            sidebar.Children.Add(top);
            Grid.SetRow(footer, 1);
            sidebar.Children.Add(footer);
            var block = new Border
            {
                Background = Theme.Ground,
                CornerRadius = new CornerRadius(Radius.Identity),
                Margin = new Thickness(Metrics.MenuBlockInset, Metrics.MenuBlockInset, 0, Metrics.MenuBlockInset),
                Padding = new Thickness(0, SidebarInset + Space.Xs, 0, 0),
                Child = sidebar,
            };

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(TitleBarHeight) });
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Metrics.SidebarWidth) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetRowSpan(block, 2);
            grid.Children.Add(block);
            Grid.SetRow(shadowReceiver, 1);
            Grid.SetColumn(shadowReceiver, 1);
            grid.Children.Add(shadowReceiver);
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
        _speechPercentBlock = null;
        _programControl = null;
        _editingWords = false;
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
        FillSettingsContent(keepScroll: !activate);
        _filling = false;
        UpdateCountdownTimer();
        if (activate)
        {
            Chrome.PlaceCentered(_window, Metrics.SettingsWidth, Metrics.SettingsHeight, 0.5);
            _window.Activate();
            _settingsFrame?.Focus(FocusState.Programmatic);
        }
    }

    private static StackPanel Identity()
    {
        var name = Widgets.Heading("Yank", TypeScale.Heading, display: true);
        name.Foreground = Theme.OnGround;
        var trail = Widgets.Text(TrailName, TypeScale.Small, strong: true);
        trail.Foreground = Theme.Highlight;
        var words = new StackPanel { Spacing = IdentityNameSpacing, VerticalAlignment = VerticalAlignment.Center };
        words.Children.Add(name);
        words.Children.Add(trail);
        var identity = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = Space.Lg,
            Padding = new Thickness(IdentityInsetSide, IdentityInsetTop, IdentityInsetSide, IdentityInsetBottom),
        };
        identity.Children.Add(Widgets.Tile(Metrics.TileSize));
        identity.Children.Add(words);
        return identity;
    }

    private void UpdateSidebarVisuals()
    {
        foreach (var (place, button) in _sidebarButtons)
        {
            var active = place == _place;
            var fill = active ? Theme.Highlight : Theme.Transparent;
            button.Background = fill;
            Widgets.Flatten(button, fill, active ? Theme.Highlight : Theme.Wash);
            if (button.Content is StackPanel { Children.Count: 2 } content && content.Children[0] is TextBlock glyph && content.Children[1] is TextBlock label)
            {
                glyph.Foreground = active ? Theme.OnHighlight : Theme.OnGround;
                label.Foreground = active ? Theme.OnHighlight : Theme.OnGround;
                label.FontWeight = active ? Microsoft.UI.Text.FontWeights.Bold : Microsoft.UI.Text.FontWeights.Normal;
            }

            AutomationProperties.SetItemStatus(button, active ? "Selected" : "");
        }
    }

    /// <summary>Builds the page. With <paramref name="keepScroll"/> a page that was already showing stays where the person scrolled it.</summary>
    private void FillSettingsContent(bool keepScroll)
    {
        if (_scroll is null)
        {
            return;
        }

        if (_place != Place.Commands)
        {
            _awakePrograms = null;
        }

        _pendingEdits.Clear();
        var keptOffset = keepScroll && _filledPlace == _place ? _scroll.VerticalOffset : 0;
        var page = _place switch
        {
            Place.History => HistoryPage(),
            Place.Devices => DevicesPage(),
            Place.Commands => CommandsPage(),
            _ => GeneralPage(),
        };
        page.Margin = new Thickness(PagePadding, Space.Xl, 0, PagePadding);
        _scroll.Content = page;
        _filledPlace = _place;
        _scroll.UpdateLayout();
        _scroll.ChangeView(null, keptOffset, null, true);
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
        _host.AutoClearSeconds.ToString(CultureInfo.InvariantCulture),
        _host.CleanLinks ? "1" : "0",
        _host.AwakeStatus,
        _host.SpeechDownloadId,
        _host.SpeechError,
        _host.SpeechModel?.Id ?? "",
        _host.SpeechReady ? "1" : "0",
        _host.SpeechModel is { } model && _host.SpeechModels.IsInstalled(model) ? "1" : "0",
        _host.SpeakerModel is { } speaker && _host.SpeechModels.IsInstalled(speaker) ? "1" : "0",
        _host.SpeechLanguage,
        _host.PhonesMayType ? "1" : "0",
        _host.ProviderConfigured ? "1" : "0",
        _host.ProviderSwitchOn ? "1" : "0",
        _host.ProviderKeyKept ? "1" : "0",
        _host.ProviderAddress,
        _host.ProviderModelEntry,
        _host.OfferCalls ? "1" : "0",
        _host.DigestEnabled ? "1" : "0",
        _host.DigestMinutes.ToString(CultureInfo.InvariantCulture),
        _host.HandOffFolder,
        _host.ChosenAgent?.Id ?? "",
        string.Join(',', AgentTool.All.Select(tool => _host.AgentFound(tool) ? tool.Id : "")),
        _host.LidClosedWorks ? "1" : "0",
        _host.TellPhoneWhenAwakeEnds ? "1" : "0",
        _host.EmailOn ? "1" : "0",
        _host.BrowserOn ? "1" : "0",
        _host.EmailBusy ? "1" : "0",
        string.Join(',', _host.OtherTokens.Select(static token => token.Id)),
        _host.RetentionDays.ToString(CultureInfo.InvariantCulture),
        _host.PanelKey.Text,
        _arming ? "1" : "0",
        _connecting ? "1" : "0",
        _host.HasAccount ? "1" : "0",
        _host.AccountRemoved ? "1" : "0",
        _host.HasOwnRecoveryKey ? "1" : "0",
        _host.Server,
        _host.RecoveryKey is null ? "0" : "1",
        _place == Place.Devices && _host.SyncBusy ? "1" : "0",
        _place == Place.Devices && _host.CanReconnectPrivateSync ? "1" : "0",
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
                _host.HasAccount ? UpToDate : "Clips stay on this PC",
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
        var grid = new Grid { MinHeight = DeviceRowHeight, Padding = new Thickness(Space.Xxl, 0, Space.Xxl, 0) };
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
        text.Children.Add(Widgets.Text(device.Name, TypeScale.Body));
        text.Children.Add(Widgets.Text(device.Detail, TypeScale.Small, secondary: true));
        Grid.SetColumn(text, 1);
        grid.Children.Add(text);
        if (device.IsThisDevice)
        {
            var label = Widgets.Text(ThisDeviceLabel, TypeScale.Body, secondary: true);
            Grid.SetColumn(label, 2);
            grid.Children.Add(label);
        }

        if (device.CanRemove)
        {
            var more = new Button
            {
                Content = new TextBlock { Text = MoreGlyph, FontFamily = Theme.Icons, FontSize = DeviceIconSize, Foreground = Theme.Ink },
                Background = Theme.Transparent,
                BorderThickness = new Thickness(0),
                Width = RowMenuSize,
                Height = RowMenuSize,
                Padding = new Thickness(0),
                VerticalAlignment = VerticalAlignment.Center,
                IsEnabled = !_host.SyncBusy,
            };
            AutomationProperties.SetName(more, $"More for {device.Name}");
            var remove = new MenuFlyoutItem { Text = "Remove" };
            remove.Click += async (_, _) =>
            {
                var pairAgain = _host.DevicesToPairAgain(device.Id);
                var pairAgainLine = pairAgain.Count == 0 ? "" : $"\n{Host.JoinNames(pairAgain)} will need to pair again.";
                if (await ConfirmDestructiveAsync($"Remove {device.Name}?", "It stops syncing. Your other devices keep working." + pairAgainLine, "Remove"))
                {
                    _host.RemoveDevice(device.Id, device.Name);
                }
            };
            more.Flyout = new MenuFlyout { Items = { remove } };
            Grid.SetColumn(more, 2);
            grid.Children.Add(more);
        }

        var line = Ruled(grid);
        AutomationProperties.SetName(line, device.IsThisDevice ? $"{device.Name}, {ThisDeviceLabel}, {device.Detail}" : $"{device.Name}, {device.Detail}");
        return line;
    }

    private UIElement Welcome()
    {
        var heading = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg, VerticalAlignment = VerticalAlignment.Center };
        heading.Children.Add(Widgets.Heading("Yank opens with", TypeScale.Heading, display: true));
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
        var instruction = Widgets.Text($"Try it: copy this line, press {_host.PanelKey.Text}, then ↵", TypeScale.Small, secondary: true, strong: true);
        instruction.TextWrapping = TextWrapping.Wrap;
        tryIt.Children.Add(instruction);
        var line = Widgets.Text("Lunch at 12:30 by the canal?", TypeScale.Body);
        line.IsTextSelectionEnabled = true;
        tryIt.Children.Add(line);
        _tryBox = new TextBox
        {
            Text = _tryText,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Height = TryItHeight,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Body,
        };
        Widgets.Boxed(_tryBox);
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
        var warning = Widgets.Text($"Windows uses {_host.PanelKey.Text}.", TypeScale.Small);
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
            ToggleRow("Daily digest", _host.DigestEnabled, _host.SetDigestEnabled),
        };
        if (_host.DigestEnabled)
        {
            rows.Add(DigestTimeRow());
        }

        page.Children.Add(Form(rows));
        page.Children.Add(VoiceGroup());
        return page;
    }

    private UIElement DigestTimeRow()
    {
        var picker = new TimePicker { Time = TimeSpan.FromMinutes(_host.DigestMinutes), MinuteIncrement = DigestMinuteStep };
        Widgets.Select(picker);
        AutomationProperties.SetName(picker, "Digest time");
        picker.TimeChanged += (_, args) => _host.SetDigestMinutes((int)args.NewTime.TotalMinutes);
        return Row("Digest time", picker);
    }

    private UIElement KeyRow()
    {
        var button = new Button
        {
            Background = Theme.Transparent,
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(Radius.Key),
            Padding = new Thickness(Space.Md, Space.Xs, Space.Md, Space.Xs),
            Content = _arming ? Widgets.Text("Press a key…", TypeScale.Body, secondary: true) : Widgets.Caps(_host.PanelKey.Text),
        };
        Widgets.Flatten(button, Theme.Transparent, Theme.Fill);
        AutomationProperties.SetName(button, $"Change Yank key, currently {_host.PanelKey.Text}");
        button.Click += (_, _) =>
        {
            _arming = true;
            RefreshSettingsContent(activate: false);
        };
        return Row("Yank key", button);
    }

    private StackPanel HistoryPage()
    {
        var page = new StackPanel { Spacing = Space.Xxxl };
        page.Children.Add(PageHeader("History"));
        var rows = new List<UIElement>
        {
            RetentionRow(),
            ToggleRow("Forget passwords and one-time codes", _host.ForgetSecrets, _host.SetForgetSecrets),
            AutoClearRow(),
            ToggleRow("Clean links when copied", _host.CleanLinks, _host.SetCleanLinks),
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

    private static string AutoClearLabel(int seconds) => seconds switch
    {
        0 => "Never",
        < 60 => seconds.ToString(CultureInfo.InvariantCulture) + " seconds",
        60 => "1 minute",
        _ when seconds % 60 == 0 => (seconds / 60).ToString(CultureInfo.InvariantCulture) + " minutes",
        _ => seconds.ToString(CultureInfo.InvariantCulture) + " seconds",
    };

    private UIElement AutoClearRow()
    {
        var options = Host.AutoClearChoices.ToList();
        if (!options.Contains(_host.AutoClearSeconds))
        {
            options.Add(_host.AutoClearSeconds);
        }

        var box = Widgets.Select(new ComboBox { Width = ControlWidth, SelectedIndex = options.IndexOf(_host.AutoClearSeconds) });
        AutomationProperties.SetName(box, "Clear the clipboard after");
        foreach (var seconds in options)
        {
            box.Items.Add(AutoClearLabel(seconds));
        }

        box.SelectionChanged += (_, _) =>
        {
            if (box.SelectedIndex >= 0 && box.SelectedIndex < options.Count && options[box.SelectedIndex] != _host.AutoClearSeconds)
            {
                _host.SetAutoClearSeconds(options[box.SelectedIndex]);
            }
        };
        return Row("Clear the clipboard after", box);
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
        var box = Widgets.Select(new ComboBox { Width = ControlWidth, SelectedIndex = Math.Max(0, IndexOf(options, _host.RetentionDays)) });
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
        var names = Widgets.Text(string.Join(", ", _host.Excluded()), TypeScale.Body, secondary: true);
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
        page.Children.Add(AiGroup());
        if (_awakePrograms is null && !_awakeListing)
        {
            _ = ListAwakeProgramsAsync();
        }

        var rows = new List<UIElement>();
        foreach (var command in CommandCatalog.Searchable.Where(item => item.Id is not (CommandCatalog.SettingsId or CommandCatalog.PauseId)))
        {
            var id = command.Id;
            if (id == UntilProgramCommandId)
            {
                rows.Add(Anchored(ProgramAnchor, ProgramRow(command.Title)));
                continue;
            }

            var run = Widgets.Quiet("Run");
            AutomationProperties.SetName(run, "Run " + command.Title);
            run.Click += (_, _) => _host.Run(id);
            rows.Add(Row(command.Title, run));
        }

        page.Children.Add(Form(rows));
        page.Children.Add(WhileAwakeGroup());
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
        page.Children.Add(Card(_deviceList));
        if (_host.HasAccount)
        {
            page.Children.Add(AccountSection());
        }

        return page;
    }

    private UIElement AccountSection() => _host.AccountRemoved ? RemovedAccountSection() : ActiveAccountSection();

    private UIElement ActiveAccountSection()
    {
        var section = new StackPanel { Spacing = Space.Lg };
        var hasOwnKey = _host.HasOwnRecoveryKey;
        var newRecovery = Widgets.Quiet(hasOwnKey ? "Make a new one…" : "Set up a separate one…");
        AutomationProperties.SetName(newRecovery, hasOwnKey ? "Make a new recovery key" : "Set up a separate recovery key");
        newRecovery.IsEnabled = !_host.SyncBusy;
        newRecovery.Click += async (_, _) =>
        {
            var confirmed = hasOwnKey
                ? await ConfirmDestructiveAsync("Make a new recovery key?", "The old one stops working.", "Make new key")
                : await ConfirmDestructiveAsync("Set up a separate recovery key?", "Your devices keep working. Yank shows the new key once.", "Set up");
            if (confirmed)
            {
                _host.MakeNewRecoveryKey();
            }
        };

        var rows = new List<UIElement>
        {
            Row("Recovery key", RecoveryControls(newRecovery)),
            EmailRow(),
            BrowserRow(),
            Row("Server", Widgets.Text(_host.Server, TypeScale.Body, secondary: true)),
        };
        if (_host.CanReconnectPrivateSync)
        {
            var reconnect = Widgets.Quiet(_host.SyncBusy ? "Connecting…" : "Reconnect");
            reconnect.IsEnabled = !_host.SyncBusy;
            reconnect.Click += async (_, _) => await _host.ReconnectPrivateSyncAsync(CloudflareClientId);
            rows.Add(Row("Private network", reconnect));
        }

        section.Children.Add(Form(rows));
        if (_host.CanReconnectCloudflare)
        {
            section.Children.Add(CloudflareAdvanced());
        }

        if (_host.OtherTokens.Count > 0)
        {
            section.Children.Add(OtherTokens(_host.OtherTokens));
        }

        return section;
    }

    /// <summary>The server ended this PC's place in the account. Clips stay; the person adds the PC again or turns sync off.</summary>
    private UIElement RemovedAccountSection()
    {
        var section = new StackPanel { Spacing = Space.Lg };
        section.Children.Add(Form(new List<UIElement>
        {
            Row("Server", Widgets.Text(_host.Server, TypeScale.Body, secondary: true)),
            Row("This PC is no longer in the account.", Widgets.Text("Your clips are still on this PC.", TypeScale.Body, secondary: true)),
        }));

        var again = Widgets.Quiet("Add this PC again");
        again.Click += (_, _) =>
        {
            _pairingConfirmDraft = "";
            _host.ForgetServer();
            _host.ClearSyncError();
            _connecting = true;
            RefreshSettingsContent(activate: false);
        };
        var turnOff = Widgets.Quiet("Turn off sync");
        turnOff.Click += async (_, _) =>
        {
            if (await ConfirmDestructiveAsync("Turn off sync?", "This PC leaves the account. Your clips stay on this PC. To sync again, add it from another device or use your recovery key.", "Turn off"))
            {
                _pairingConfirmDraft = "";
                _host.ForgetServer();
            }
        };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(turnOff);
        buttons.Children.Add(again);
        section.Children.Add(buttons);
        return section;
    }

    private UIElement LockedCard()
    {
        var recoveryPending = _host.RecoveryKey is not null;
        var stack = new StackPanel { Spacing = Space.Md };
        stack.Children.Add(Widgets.Text(recoveryPending ? "Unlock to view recovery key" : "Unlock to change devices", TypeScale.Body, strong: true));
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

    private FrameworkElement RecoveryControls(Button newRecovery)
    {
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        controls.Children.Add(new TextBlock
        {
            Text = _host.RecoveryStatus,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Body,
            Foreground = Theme.Secondary,
            VerticalAlignment = VerticalAlignment.Center,
        });
        controls.Children.Add(newRecovery);
        return controls;
    }

    private UIElement RecoveryCard(string recovery)
    {
        var stack = new StackPanel { Spacing = Space.Lg };
        var explanation = Widgets.Text("It is the only way back if you lose every device. Yank shows it once.", TypeScale.Body);
        explanation.TextWrapping = TextWrapping.Wrap;
        stack.Children.Add(explanation);
        stack.Children.Add(new Border
        {
            Background = Theme.Canvas,
            CornerRadius = new CornerRadius(Radius.Field),
            Padding = new Thickness(Space.Xl),
            Child = new TextBlock
            {
                Text = Widgets.FormatGroupedCode(recovery, RecoveryGroupsPerLine),
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Body,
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
        stack.Children.Add(Widgets.Text("Copying keeps it out of your history.", TypeScale.Small, secondary: true));
        return stack;
    }

    private static TextBlock DigitsBlock(string digits) => new()
    {
        Text = digits,
        FontFamily = Theme.Mono,
        FontSize = TypeScale.Large,
        FontWeight = Microsoft.UI.Text.FontWeights.Bold,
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
                TypeScale.Body,
                secondary: true));
            if (_host.JoinDigits.Length > 0)
            {
                stack.Children.Add(DigitsBlock(_host.JoinDigitsText));
            }

            var (left, shown) = Widgets.FormatCountdown(_host.JoinExpiresAt, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            _countdownBlock = Widgets.Text(left == 0 ? "Expired" : $"Waiting · expires in {shown}", TypeScale.Small, secondary: true);
            stack.Children.Add(_countdownBlock);
            var stop = Widgets.Quiet("Cancel");
            stop.Click += (_, _) => _host.CancelPairing();
            stack.Children.Add(stop);
            return stack;
        }

        stack.Children.Add(Widgets.Text("Confirmation code", TypeScale.Small, secondary: true));
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md };
        row.Children.Add(new TextBlock
        {
            Text = _host.JoinConfirmation,
            FontFamily = Theme.Mono,
            FontSize = TypeScale.Large,
            FontWeight = Microsoft.UI.Text.FontWeights.Bold,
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
        _countdownBlock = Widgets.Text(remaining == 0 ? "Expired" : $"Waiting · expires in {formatted}", TypeScale.Small, secondary: true);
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
            var instruction = Widgets.Text("Scan it with Yank on the other device, or open the link there.", TypeScale.Body);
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
                    _host.ShowHud("Could not copy the link", undo: false);
                }
            };
            explain.Children.Add(copyLink);
            explain.Children.Add(new TextBlock
            {
                Text = _host.OfferCode,
                FontFamily = Theme.Mono,
                FontSize = TypeScale.Small,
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

        _offerStatusBlock = Widgets.Text(_host.OfferStatus, TypeScale.Body, secondary: true);
        _offerStatusBlock.TextWrapping = TextWrapping.Wrap;
        _countdownBlock = Widgets.Text(expired ? "Expired" : $"Expires in {formatted}", TypeScale.Body, secondary: true);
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
            stack.Children.Add(Widgets.Text($"Add “{_host.OfferGuestName}”?", TypeScale.Body, strong: true));
            stack.Children.Add(Widgets.Text("Check that it shows the same number.", TypeScale.Body, secondary: true));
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
        SyncProvider?[] providers = [null, .. Enum.GetValues<SyncProvider>()
            .Where(PrivateSyncTransport.IsAvailable).Select(static provider => (SyncProvider?)provider)];
        var network = Widgets.Select(new ComboBox { Width = ControlWidth, IsEnabled = !_host.SyncBusy });
        AutomationProperties.SetName(network, "Connection");
        foreach (var provider in providers)
        {
            network.Items.Add(provider?.ToString() ?? "Automatic");
        }

        network.SelectedIndex = Math.Max(0, Array.IndexOf(providers, _connectProvider));

        var link = Field(ConnectFieldName);
        link.AcceptsReturn = true;
        link.TextWrapping = TextWrapping.Wrap;
        link.MinHeight = Metrics.RowHeight;
        link.Height = double.NaN;
        link.Text = _connectText;
        link.IsEnabled = !_host.SyncBusy;
        var help = Widgets.Text("", TypeScale.Small, secondary: true);
        help.TextWrapping = TextWrapping.Wrap;
        var advanced = CloudflareAdvanced();

        var back = Widgets.Quiet("Back");
        back.IsEnabled = !_host.SyncBusy;
        back.Click += (_, _) =>
        {
            _connectText = "";
            _connectProvider = null;
            _cloudflareClientIdDraft = null;
            _cloudflareAdvancedOpen = false;
            _host.ClearSyncError();
            _connecting = false;
            RefreshSettingsContent(activate: false);
        };

        var primary = Widgets.Primary("");
        primary.IsEnabled = !_host.SyncBusy;
        var caption = Widgets.Text(_host.SyncBusy ? "Connecting…" : "Connect", TypeScale.Body, strong: true);
        caption.Foreground = Theme.Canvas;
        primary.Content = caption;
        primary.Click += (_, _) => _host.Connect(_connectText, _connectProvider, CloudflareClientId);

        void UpdateHelp()
        {
            var suggested = _connectProvider is null ? _host.SuggestedSyncProvider(_connectText) : null;
            var cloudflare = (_connectProvider ?? suggested) == SyncProvider.Cloudflare;
            advanced.Visibility = cloudflare ? Visibility.Visible : Visibility.Collapsed;
            help.Text = _connectProvider == SyncProvider.Cloudflare || (cloudflare && string.IsNullOrWhiteSpace(_connectText))
                ? "For the first device, leave the link blank. Cloudflare will ask for permission to read Workers KV."
                : suggested is { } provider && provider != SyncProvider.Direct
                    ? $"This link uses {provider}."
                    : "Whoever runs the server sends this link. It works once.";
        }

        network.SelectionChanged += (_, _) =>
        {
            if (network.SelectedIndex >= 0)
            {
                _connectProvider = providers[network.SelectedIndex];
                UpdateHelp();
            }
        };
        link.TextChanged += (_, _) =>
        {
            _connectText = link.Text;
            UpdateHelp();
        };
        UpdateHelp();

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(back);
        buttons.Children.Add(primary);

        var form = new StackPanel { Spacing = Space.Md };
        form.Children.Add(Row("Connection", network));
        form.Children.Add(link);
        form.Children.Add(help);
        form.Children.Add(advanced);
        if (_host.SyncError.Length > 0)
        {
            form.Children.Add(ErrorText(_host.SyncError));
        }

        form.Children.Add(buttons);
        return form;
    }

    private string CloudflareClientId => _cloudflareClientIdDraft ?? _host.CloudflareClientId;

    private Expander CloudflareAdvanced()
    {
        var field = Field(CloudflareClientIdFieldName);
        field.PlaceholderText = "";
        field.IsSpellCheckEnabled = false;
        field.IsTextPredictionEnabled = false;
        field.Text = CloudflareClientId;
        field.IsEnabled = !_host.SyncBusy;
        field.TextChanged += (_, _) => _cloudflareClientIdDraft = field.Text;

        var help = Widgets.Text("Leave the client ID blank to use the default.", TypeScale.Small, secondary: true);
        help.TextWrapping = TextWrapping.Wrap;
        AutomationProperties.SetHelpText(field, help.Text);

        var content = new StackPanel { Spacing = Space.Sm };
        content.Children.Add(Widgets.Text(CloudflareClientIdFieldName, TypeScale.Body));
        content.Children.Add(field);
        content.Children.Add(help);

        var advanced = new Expander
        {
            Header = Widgets.Text("Advanced", TypeScale.Small),
            Content = content,
            IsExpanded = _cloudflareAdvancedOpen,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        advanced.Expanding += (_, _) => _cloudflareAdvancedOpen = true;
        advanced.Collapsed += (_, _) => _cloudflareAdvancedOpen = false;
        return advanced;
    }

    private static TextBlock ErrorText(string message)
    {
        var text = Widgets.Text(message, TypeScale.Small);
        text.Foreground = Theme.Danger;
        text.TextWrapping = TextWrapping.Wrap;
        return text;
    }

    /// <summary>A titled group of rows inside a page. The caller adds the rows after the heading.</summary>
    private static StackPanel Group(string title)
    {
        var group = new StackPanel { Spacing = Space.Lg };
        var heading = Widgets.Section(title);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        group.Children.Add(heading);
        return group;
    }

    private static Grid PageHeader(string title, Button? action = null)
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var heading = Widgets.Heading(title, TypeScale.Heading, display: true);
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

    private static Border Card(UIElement child)
    {
        var card = new Border
        {
            Child = child,
            Background = Theme.Card,
            CornerRadius = new CornerRadius(Radius.Card),
        };
        Widgets.Elevate(card);
        return card;
    }

    private static Border Form(IEnumerable<UIElement> rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows)
        {
            stack.Children.Add(row);
        }

        if (stack.Children.LastOrDefault() is Border last)
        {
            last.BorderThickness = new Thickness(0);
        }

        return Card(stack);
    }

    private static Border Ruled(UIElement child) => new()
    {
        Child = child,
        BorderBrush = Theme.Divider,
        BorderThickness = new Thickness(0, 0, 0, 1),
    };

    private static Border Row(string title, FrameworkElement control)
    {
        var grid = new Grid { Height = Metrics.RowHeight, Padding = new Thickness(Space.Xxl, 0, Space.Xxl, 0) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var label = Widgets.Text(title, TypeScale.Body);
        label.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(label);
        control.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
        return Ruled(grid);
    }

    private static UIElement ToggleRow(string title, bool value, Action<bool> apply)
    {
        var toggle = Switch.Create(value);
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
            FontSize = TypeScale.Body,
            Height = Metrics.ButtonHeight,
        };
        Widgets.Boxed(box);
        AutomationProperties.SetName(box, name);
        return box;
    }

    private static void FlashCopied(Button button)
    {
        var original = button.Tag as string ?? (button.Content is TextBlock tb && tb.Text != "Copied" ? tb.Text : "Copy");
        button.Tag = original;
        button.Content = Widgets.Text("Copied", TypeScale.Body, strong: true);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            button.Content = Widgets.Text(original, TypeScale.Body, strong: true);
        };
        timer.Start();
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
                FontSize = TypeScale.Body,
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

    private UIElement OtherTokens(IReadOnlyList<InboxTokenInfo> tokens)
    {
        var rows = new List<UIElement>();
        foreach (var token in tokens)
        {
            var revoke = Widgets.Quiet("Revoke");
            AutomationProperties.SetName(revoke, $"Revoke {token.Name}");
            revoke.IsEnabled = !_host.EmailBusy;
            revoke.Click += (_, _) => _host.RevokeToken(token.Id, token.Name);
            rows.Add(Row(token.Name, revoke));
        }

        var list = new StackPanel { Spacing = Space.Sm };
        list.Children.Add(Widgets.Section("Other tokens"));
        list.Children.Add(Form(rows));
        return list;
    }

    private UIElement EmailRow()
    {
        const string title = "Send to Yank by email";
        var toggle = Switch.Create(_host.EmailOn, !_host.EmailBusy);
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

    private UIElement BrowserRow()
    {
        const string title = "Save from the browser";
        var toggle = Switch.Create(_host.BrowserOn, !_host.EmailBusy);
        AutomationProperties.SetName(toggle, title);
        toggle.Toggled += async (_, _) =>
        {
            if (toggle.IsOn == _host.BrowserOn)
            {
                return;
            }

            if (toggle.IsOn)
            {
                _host.TurnOnBrowser();
            }
            else if (await ConfirmDestructiveAsync("Turn off saving from the browser?", "The browser extension stops working straight away.", "Turn off"))
            {
                _host.TurnOffBrowser();
            }

            if (!_host.EmailBusy)
            {
                RefreshSettingsContent(activate: false);
            }
        };
        return Row(title, toggle);
    }

    /// <summary>Shows the key of the browser switch once. It is not stored anywhere on this PC.</summary>
    private async Task ShowBrowserKeyAsync(string key)
    {
        if (_dialogOpen || _window.Content?.XamlRoot is not XamlRoot root)
        {
            return;
        }

        _dialogOpen = true;
        try
        {
            var body = new StackPanel { Spacing = Space.Lg };
            body.Children.Add(Widgets.Text("Shown once. Save this before closing.", TypeScale.Body, secondary: true));
            body.Children.Add(CopyField("Browser extension key", key));
            var dialog = new ContentDialog
            {
                Title = "Save from the browser",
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
            _host.BrowserKeySeen();
        }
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
            body.Children.Add(Widgets.Text("Shown once. Save these before closing.", TypeScale.Body, secondary: true));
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
            FontSize = TypeScale.Body,
            Height = Metrics.ButtonHeight,
        };
        Widgets.Boxed(box);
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
        stack.Children.Add(Widgets.Text(label, TypeScale.Small, secondary: true));
        stack.Children.Add(field);
        return stack;
    }

    private ContentControl Frame(UIElement child)
    {
        var frame = new ContentControl
        {
            Background = Theme.Canvas,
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
