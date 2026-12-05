// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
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
    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly string[] _places = ["General", "Clipboard", "Launcher", "Sync", "About"];
    private string _place = "General";
    private bool _filling;
    private string? _arm;
    private Border? _launcherCap;
    private Border? _clipboardCap;
    private TextBlock? _syncStatusBlock;
    private TextBlock? _offerStatusBlock;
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

    public YankWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Settings);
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

        RebuildSettings(activate: true);
    }

    public bool IsVisible => _window.AppWindow.IsVisible;
    public nint WindowHandle => Chrome.Handle(_window);

    public void Hide()
    {
        _window.AppWindow.Hide();
        _host.Lock.LockIfImmediate();
    }

    private void OnHostChanged()
    {
        if (_filling || !_window.AppWindow.IsVisible || _host.WelcomePending || _place.Length == 0)
        {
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

        RebuildSettings(activate: false);
    }

    private void RebuildSettings(bool activate)
    {
        _filling = true;
        _syncStatusBlock = null;
        _offerStatusBlock = null;
        _deviceList = null;
        _deviceKey = "";
        _lastStructureKey = SettingsStructureKey();
        _window.Content = Settings();
        _filling = false;
        if (activate)
        {
            Chrome.PlaceCentered(_window, Metrics.SettingsWidth, Metrics.SettingsHeight, 0.5);
            _window.Activate();
            if (_window.Content is Control page)
            {
                page.Focus(FocusState.Programmatic);
            }
        }
    }

    private string SettingsStructureKey() => string.Join('|',
        _place,
        Theme.Dark ? "1" : "0",
        _host.StartWithWindows ? "1" : "0",
        _host.Paused ? "1" : "0",
        _host.HistoryLimit.ToString(CultureInfo.InvariantCulture),
        _host.AppSort,
        _host.LauncherKey.Text,
        _host.ClipboardKey.Text,
        _arm ?? "",
        _host.HasAccount ? "1" : "0",
        _host.Server,
        _host.WebClientAddress,
        _host.RecoveryKey is null ? "0" : "1",
        _host.OfferCode,
        _host.OfferAwaitingConfirmation ? "1" : "0",
        _host.OfferWaitingForDevice ? "1" : "0",
        _host.JoinConfirmation,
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
        list.Children.Add(Widgets.Text("Devices", 12, secondary: true, semibold: true));
        foreach (var (name, platform) in devices)
        {
            list.Children.Add(Widgets.Text(name + " · " + platform, 14));
        }
    }

    private static string DeviceKey(IReadOnlyList<(string Name, string Platform)> devices) =>
        string.Join('\n', devices.Select(device => device.Name + "\u001f" + device.Platform));

    private UIElement Welcome()
    {
        var root = new StackPanel { Padding = new Thickness(24), Spacing = 20, VerticalAlignment = VerticalAlignment.Center };
        root.Children.Add(Widgets.Wordmark(24));
        var launcher = KeyRow("Open Yank", _host.LauncherKey.Text, out _launcherCap);
        var clipboard = KeyRow("Clipboard", _host.ClipboardKey.Text, out _clipboardCap);
        root.Children.Add(launcher);
        root.Children.Add(clipboard);
        if (!_host.LauncherRegistered && _host.LauncherKey.Text == HotkeyGesture.LauncherDefault.Text)
        {
            root.Children.Add(Widgets.Text("Windows uses Alt+Space.", 14));
            var alternate = Widgets.Quiet("Use Ctrl+Alt+Space");
            alternate.Click += (_, _) =>
            {
                if (_host.SetLauncherKey(HotkeyGesture.AlternateLauncher))
                {
                    ShowWelcome();
                }
            };
            root.Children.Add(alternate);
        }

        var start = Widgets.Primary("Start");
        start.Click += (_, _) => PlayStart(start);
        root.Children.Add(start);
        return Frame(root);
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

    private UIElement Settings()
    {
        var search = new TextBox
        {
            PlaceholderText = "Search",
            Text = _searchQuery,
            FontFamily = Theme.Sans,
            FontSize = 14,
            Height = Metrics.RowHeight,
            BorderThickness = new Thickness(0),
            Background = Theme.Transparent,
            UseSystemFocusVisuals = true,
        };
        AutomationProperties.SetName(search, "Search");
        var content = new StackPanel { Spacing = 0 };
        var scroll = new ScrollViewer { Content = content, Padding = new Thickness(24, 8, 24, 16) };
        void Fill(string query)
        {
            content.Children.Clear();
            var blocks = Blocks().Where(block => query.Length == 0 ? block.Place == _place : Matches(block, query)).ToList();
            var seen = "";
            foreach (var block in blocks)
            {
                if (query.Length > 0 && block.Place != seen)
                {
                    seen = block.Place;
                    var heading = Widgets.Text(block.Place, 12, secondary: true, semibold: true);
                    heading.Height = Metrics.SectionHeight;
                    content.Children.Add(heading);
                }

                content.Children.Add(block.Build());
            }
        }

        search.TextChanged += (_, _) =>
        {
            _searchQuery = search.Text;
            Fill(_searchQuery.Trim());
        };
        var sidebar = new StackPanel { Width = Metrics.SidebarWidth, Padding = new Thickness(12, 16, 12, 12), Spacing = 2 };
        sidebar.Children.Add(Widgets.Wordmark(24));
        foreach (var place in _places)
        {
            var name = place;
            var button = new Button
            {
                Content = Widgets.Text(name, 14, semibold: name == _place),
                Background = name == _place ? Theme.Selection : Theme.Transparent,
                BorderThickness = new Thickness(name == _place ? 3 : 0, 0, 0, 0),
                BorderBrush = Theme.AccentInk,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Height = Metrics.RowHeight,
            };
            button.Click += (_, _) =>
            {
                _place = name;
                _searchQuery = "";
                RebuildSettings(activate: false);
            };
            sidebar.Children.Add(button);
        }

        var main = new Grid();
        main.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        main.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        main.Children.Add(search);
        Grid.SetRow(scroll, 1);
        main.Children.Add(scroll);
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Metrics.SidebarWidth) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.Children.Add(sidebar);
        Grid.SetColumn(main, 1);
        grid.Children.Add(main);
        Fill(_searchQuery.Trim());
        return Frame(grid);
    }

    private IEnumerable<Block> Blocks()
    {
        yield return new Block("General", "Start with Windows", ["startup", "login"], () => ToggleRow("Start with Windows", _host.StartWithWindows, _host.SetStartWithWindows));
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
        if (_host.Lock.IsEnabled || _searchQuery.Trim().Length > 0)
        {
            yield return new Block(
                "General",
                "Require after",
                ["lock", "touch id", "face id", "biometric", "password", "windows hello", "hello", "timeout", "idle", "after"],
                LockTimeoutRow);
        }
        yield return new Block("Clipboard", "History", ["history", "limit"], () =>
        {
            var box = new NumberBox
            {
                Value = _host.HistoryLimit,
                Minimum = 1,
                Maximum = Metrics.HistoryLimitMax,
                SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
                Width = 120,
            };
            box.ValueChanged += (_, args) =>
            {
                if (!double.IsNaN(args.NewValue))
                {
                    _host.SetHistoryLimit((int)args.NewValue);
                }
            };
            return Row("History", box);
        });
        yield return new Block("Clipboard", "Never keep copies from", ["password", "exclude", "app"], Excluded);
        yield return new Block("Launcher", "Open Yank", ["hotkey", "shortcut", "space"], () => KeyButton("Open Yank", _host.LauncherKey.Text, "launcher"));
        yield return new Block("Launcher", "Clipboard", ["hotkey", "shortcut", "paste"], () => KeyButton("Clipboard", _host.ClipboardKey.Text, "clipboard"));
        yield return new Block("Launcher", "Applications", ["sort", "apps"], SortRow);
        yield return new Block("Sync", "Sync", ["server", "account", "pair", "recovery", "sync", "devices", "headers"], SyncBlock);
        yield return new Block("About", "About", ["version"], About);
    }

    private UIElement Excluded()
    {
        var stack = new StackPanel();
        stack.Children.Add(Widgets.Text("Never keep copies from", 14));
        var add = new TextBox
        {
            PlaceholderText = "Program",
            Text = _excludedDraft,
            FontFamily = Theme.Sans,
            FontSize = 14,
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
        var stack = new StackPanel { Spacing = 8 };
        if (_host.Lock.IsLocked)
        {
            var recoveryPending = _host.RecoveryKey is not null;
            if (!recoveryPending && _host.HasAccount)
            {
                stack.Children.Add(Widgets.Text(_host.Server, 14, secondary: true));
                _syncStatusBlock = Widgets.Text(_host.SyncStatus, 12, secondary: true);
                stack.Children.Add(_syncStatusBlock);
            }

            stack.Children.Add(Widgets.Text(recoveryPending ? "Unlock to view recovery key" : "Unlock to change sync settings", 14, semibold: true));
            if (_host.Lock.ErrorMessage is string error && error.Length > 0)
            {
                var errBlock = Widgets.Text(error, 12);
                errBlock.Foreground = Theme.Danger;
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
            var keyText = new TextBlock
            {
                Text = recovery,
                FontFamily = Theme.Sans,
                FontSize = 14,
                Foreground = Theme.Ink,
                TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = false,
            };
            var keyPlate = new Border
            {
                Background = Theme.Group,
                CornerRadius = new CornerRadius(Metrics.Corner),
                Padding = new Thickness(12),
                Child = keyText,
            };
            stack.Children.Add(keyPlate);
            var saved = Widgets.Primary("I saved it");
            saved.Click += (_, _) => _host.RecoverySaved();
            var copy = Widgets.Quiet("Copy");
            copy.Click += (_, _) => _host.CopyRecoveryKey();
            stack.Children.Add(saved);
            stack.Children.Add(copy);
            return stack;
        }

        if (_host.HasAccount)
        {
            stack.Children.Add(Widgets.Text(_host.Server, 14, secondary: true));
            _syncStatusBlock = Widgets.Text(_host.SyncStatus, 12, secondary: true);
            stack.Children.Add(_syncStatusBlock);
            stack.Children.Add(HeadersSection(() => _host.Server));
            _deviceList = new StackPanel { Spacing = 8 };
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

                RebuildSettings(activate: false);
            };
            stack.Children.Add(webClient);
            if (_webClientError.Length > 0)
            {
                var webErr = Widgets.Text(_webClientError, 12);
                webErr.Foreground = Theme.Danger;
                stack.Children.Add(webErr);
            }

            stack.Children.Add(saveWebClient);
            if (_host.OfferCode.Length == 0)
            {
                var now = Widgets.Primary("Sync now");
                now.Click += (_, _) => _host.SyncNow();
                stack.Children.Add(now);
            }

            if (_host.OfferCode.Length > 0)
            {
                stack.Children.Add(Widgets.Text(_host.OfferCode, 20, semibold: true));
                _offerStatusBlock = Widgets.Text(_host.OfferStatus, 12, secondary: true);
                stack.Children.Add(_offerStatusBlock);
                if (_host.OfferAwaitingConfirmation)
                {
                    var confirm = Field("Confirmation code");
                    confirm.Text = _pairingConfirmDraft;
                    confirm.TextChanged += (_, _) => _pairingConfirmDraft = confirm.Text;
                    stack.Children.Add(confirm);
                    var pair = Widgets.Primary("Pair");
                    pair.Click += (_, _) => _host.ApproveOffer(_pairingConfirmDraft);
                    stack.Children.Add(pair);
                }

                var cancel = Widgets.Quiet("Cancel");
                cancel.Click += (_, _) =>
                {
                    _pairingConfirmDraft = "";
                    _host.CancelPairing();
                };
                stack.Children.Add(cancel);
            }
            else
            {
                var offer = Widgets.Quiet("Pair a device");
                offer.Click += (_, _) =>
                {
                    _pairingConfirmDraft = "";
                    _host.BeginOffer(_host.Server);
                };
                stack.Children.Add(offer);
            }

            var forget = Widgets.Quiet("Forget this server");
            forget.Click += (_, _) =>
            {
                _pairingConfirmDraft = "";
                _host.ForgetServer();
            };
            stack.Children.Add(forget);
            return stack;
        }

        if (_host.JoinConfirmation.Length > 0)
        {
            stack.Children.Add(Widgets.Text("Confirmation code", 12, secondary: true));
            stack.Children.Add(Widgets.Text(_host.JoinConfirmation, 20, semibold: true));
            var cancel = Widgets.Quiet("Cancel");
            cancel.Click += (_, _) => _host.CancelPairing();
            stack.Children.Add(cancel);
            return stack;
        }

        _syncStatusBlock = Widgets.Text(_host.SyncStatus, 14, secondary: true);
        stack.Children.Add(_syncStatusBlock);

        var server = Field("Server");
        server.Text = _syncServer;
        var headers = HeadersSection(() => _syncServer);
        server.TextChanged += (_, _) =>
        {
            _syncServer = server.Text;
            headers.IsExpanded = false;
        };

        var secret = Field("Enrol token");
        secret.Text = _syncSecret;
        secret.TextChanged += (_, _) => _syncSecret = secret.Text;

        var primary = Widgets.Primary("Create account");
        var form = new StackPanel { Spacing = 8 };
        var create = Widgets.Quiet("Create account");
        var join = Widgets.Quiet("Join");
        var recover = Widgets.Quiet("Use recovery key");
        void ShowMode(string next)
        {
            _syncMode = next;
            headers.IsExpanded = false;
            form.Children.Clear();
            form.Children.Add(server);
            form.Children.Add(headers);
            if (next == "create")
            {
                secret.PlaceholderText = "Enrol token";
                AutomationProperties.SetName(secret, "Enrol token");
                form.Children.Add(secret);
                primary.Content = Widgets.Text("Create account", 14);
                ((TextBlock)primary.Content).Foreground = Theme.OnAmber;
            }
            else if (next == "join")
            {
                secret.PlaceholderText = "Pairing code";
                AutomationProperties.SetName(secret, "Pairing code");
                form.Children.Add(secret);
                primary.Content = Widgets.Text("Join", 14);
                ((TextBlock)primary.Content).Foreground = Theme.OnAmber;
            }
            else
            {
                secret.PlaceholderText = "Recovery key";
                AutomationProperties.SetName(secret, "Recovery key");
                form.Children.Add(secret);
                primary.Content = Widgets.Text("Use recovery key", 14);
                ((TextBlock)primary.Content).Foreground = Theme.OnAmber;
            }

            form.Children.Add(primary);
            create.Visibility = next == "create" ? Visibility.Collapsed : Visibility.Visible;
            join.Visibility = next == "join" ? Visibility.Collapsed : Visibility.Visible;
            recover.Visibility = next == "recover" ? Visibility.Collapsed : Visibility.Visible;
        }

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
        create.Click += (_, _) => ShowMode("create");
        join.Click += (_, _) => ShowMode("join");
        recover.Click += (_, _) => ShowMode("recover");
        ShowMode(_syncMode);
        stack.Children.Add(form);
        stack.Children.Add(create);
        stack.Children.Add(join);
        stack.Children.Add(recover);
        return stack;
    }

    private Expander HeadersSection(Func<string> address)
    {
        var body = new StackPanel { Spacing = 8 };
        var error = Widgets.Text("", 12);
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
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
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
                FontSize = 14,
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
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            actions.Children.Add(save);
            actions.Children.Add(cancel);
            body.Children.Clear();
            body.Children.Add(name);
            body.Children.Add(value);
            body.Children.Add(actions);
            name.Focus(FocusState.Programmatic);
        }

        var note = Widgets.Text("Sent with every request to this server.", 12, secondary: true);
        note.TextWrapping = TextWrapping.Wrap;
        var content = new StackPanel { Spacing = 8 };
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
        var stack = new StackPanel { Spacing = 8 };
        stack.Children.Add(Widgets.Wordmark(24));
        stack.Children.Add(Widgets.Text("1.0.0", 14, secondary: true));
        return stack;
    }

    private UIElement KeyButton(string title, string gesture, string which)
    {
        var button = Widgets.Quiet(_arm == which ? "Press a key" : gesture);
        button.Click += (_, _) =>
        {
            _arm = which;
            RebuildSettings(activate: false);
        };
        return Row(title, button);
    }

    private static UIElement ToggleRow(string title, bool value, Action<bool> apply)
    {
        var toggle = new ToggleSwitch { IsOn = value, OnContent = "", OffContent = "", MinWidth = 0 };
        toggle.Toggled += (_, _) => apply(toggle.IsOn);
        return Row(title, toggle);
    }

    private static Grid Row(string title, FrameworkElement control)
    {
        var grid = new Grid { Height = Metrics.RowHeight };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var label = Widgets.Text(title, 14);
        label.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(label);
        control.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
        return grid;
    }

    private static StackPanel KeyRow(string title, string gesture, out Border cap)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Height = Metrics.RowHeight };
        row.Children.Add(Widgets.Text(title, 14));
        var caps = Widgets.Caps(gesture);
        cap = caps.Children.Count > 0 && caps.Children[0] is Border first ? first : new Border();
        row.Children.Add(caps);
        return row;
    }

    private static TextBox Field(string name)
    {
        var box = new TextBox
        {
            PlaceholderText = name,
            FontFamily = Theme.Sans,
            FontSize = 14,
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
        };
        frame.PreviewKeyDown += (_, args) => OnKey(args);
        return frame;
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.C && KeyState.Control() && _place == "Sync" && _host.RecoveryKey is not null)
        {
            args.Handled = true;
            _host.CopyRecoveryKey();
            return;
        }

        if (args.Key == VirtualKey.Z && KeyState.Control())
        {
            args.Handled = true;
            _host.Undo();
            return;
        }

        if (_arm is null || args.Key is VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows)
        {
            return;
        }

        args.Handled = true;
        var gesture = HotkeyGesture.FromKey(args.Key, KeyState.Control(), KeyState.Alt(), KeyState.Shift(), KeyState.Win());
        var which = _arm;
        _arm = null;
        if (gesture is null)
        {
            RebuildSettings(activate: false);
            return;
        }

        if (which == "launcher")
        {
            _host.SetLauncherKey(gesture);
        }
        else
        {
            _host.SetClipboardKey(gesture);
        }

        RebuildSettings(activate: false);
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
