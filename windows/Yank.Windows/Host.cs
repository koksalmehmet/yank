// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.Data.Sqlite;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Win32;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using Windows.UI.ViewManagement;

namespace Yank.Windows;

internal sealed partial class Host
{
    private const int HotkeyPanel = 1;
    private const int HotkeySettings = 3;

    private const int HotkeyCommandBase = 100;
    private const int HotkeyTaken = 1409;
    private const int PairingMinutes = 10;
    private const int ShareDefaultDays = 7;
    private const int BgraBytesPerPixel = 4;
    private const int PanelHideSettleMilliseconds = 150;
    private const string KeyWelcome = "welcome.done";
    private const string KeyPanel = "hotkey.launcher";
    private const string KeyPanelMigrated = "hotkey.panelMigrated";
    private const string KeyAliasesMigrated = "saved.aliasesMigrated";
    private const string BrowserKind = "browser";
    private const int MaxMigratedBytes = 64 * 1024;
    private const int MaxMigratedNameLength = 60;
    private const string AliasPrefix = "alias.";
    private const string SnippetIdPrefix = "snippet:";
    private const string LegacyLauncherKey = "Alt+Space";
    private const string KeyRetention = KeepFor.DaysKey;
    private const string KeyForgetSecrets = "capture.forgetSecrets";
    private const string KeyShowInTray = "ui.showInTray";
    private const string KeyServer = "sync.server";
    private const string KeyWebClient = "sync.webClient";
    private const string KeyProtected = "sync.protected";
    private const string KeyRetired = "sync.retired";
    private const string KeyPendingServer = "sync.pendingServer";
    private const string KeyPendingProtected = "sync.pendingProtected";
    private const string KeyRecoverySeen = "sync.recoverySeen";
    private const string KeyPaused = "capture.paused";
    private const string KeyStartup = "start.windows";
    private const string KeyAppLockEnabled = "app.lock.enabled";
    private const string KeyAppLockTimeout = "app.lock.timeout";
    private const string RunPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValue = "Yank";
    private const string SyncLockedMessage = "Unlock Yank to change sync settings.";
    private const string ConnectNotRecognised = "That is not an invite link, a pairing link or a saved recovery key.";

    public static Host Shared { get; } = new();

    public static IReadOnlyList<int> RetentionChoices => KeepFor.Choices;

    private DispatcherQueue _queue = null!;
    private MessageHook _hook = null!;
    private TrayIcon _tray = null!;
    private HudWindow _hud = null!;
    private Notifier _notifier = null!;
    private PanelWindow _panel = null!;
    private MenuWindow _menu = null!;
    private YankWindow _yank = null!;
    private PickerWindow _picker = null!;
    private Window _anchor = null!;
    private UISettings _ui = null!;
    private readonly CngDeviceKeyStore _deviceKeys = new();
    private readonly ProtectedGrantStore _grants;
    private readonly PrivateSyncTransport _privateSync;
    private AccountKeys? _keys;
    private SyncClient? _client;
    private SyncEngine? _engine;
    private CancellationTokenSource? _syncCts;
    private CancellationTokenSource? _shareCts;
    private long _accountGeneration;
    private readonly object _pendingSeedGate = new();
    private PairingOffer? _offer;
    private CancellationTokenSource? _pairing;
    private Action? _undo;
    private UndoScope _undoScope;
    private const int ToastTitleChars = 40;
    private string _lastDeletedTitle = "";
    private readonly List<ClipRecord> _pendingDeletedClips = [];
    private readonly List<SnippetRecord> _pendingDeletedSnippets = [];
    private IReadOnlyList<IndexedApp> _apps = [];

    private enum UndoScope
    {
        None,
        Clip,
        Snippet,
    }
    private IReadOnlyList<IndexedFile> _files = [];
    private nint _pasteTarget;
    private long _suppressUntil;
    private bool _syncing;
    private bool _serverEndedAccount;
    private string _panelQuery = "";
    private ServerDeviceList? _serverDevices;
    private bool _serverRotatesKeys;
    private bool _serverPairsWithoutTyping;
    private Dictionary<string, string>? _deviceNames;
    private string _deviceNamesScope = "";
    private DispatcherTimer _debounce = null!;

    private Host()
    {
        Database = new YankDatabase(Paths.Database);
        _grants = new ProtectedGrantStore(Database);
        _privateSync = new PrivateSyncTransport(Database);
    }

    public YankDatabase Database { get; }
    public AppLock Lock { get; } = new();
    public event Action? Changed;
    public bool Quitting { get; private set; }
    public bool SyncNeedsAttention { get; private set; }
    public bool CanReconnectPrivateSync => SyncNeedsAttention && SavedPrivateProvider is not null;
    public bool CanReconnectCloudflare => SyncNeedsAttention && SavedPrivateProvider == SyncProvider.Cloudflare;
    public string CloudflareClientId => _privateSync.CloudflareClientId ?? "";
    private SyncProvider? SavedPrivateProvider => HasAccount && !_serverEndedAccount && Server.Length > 0
        ? _privateSync.SavedProvider(new Uri(Server)) : null;

    /// <summary>The tray line for devices, in the words of the other platforms. A sync that failed says so only here, never with its raw message.</summary>
    public string DevicesStatus => _syncing ? "Devices: syncing" : SyncNeedsAttention ? "Devices: needs attention" : "Devices: up to date";

    /// <summary>The server ended this PC's place in the account. Clips stay; only adding it again or turning sync off is left.</summary>
    public bool AccountRemoved => _serverEndedAccount;
    public bool Paused { get; private set; }
    public bool WelcomePending => Database.GetSetting(KeyWelcome) != "1";
    public bool HasAccount => _keys is not null;
    public string Server { get; private set; } = "";
    public string WebClientAddress { get; private set; } = "";
    public string ActiveScope => _keys is null || Server.Length == 0 ? "" : YankDatabase.AccountScope(Server, _keys.AccountId);
    public string? RecoveryKey => RecoveryKeyText();
    public bool HasPendingUndo => _undo is not null;
    public bool IsSyncing => _syncing;
    public bool SyncBusy { get; private set; }
    public string SyncError { get; private set; } = "";
    public bool PanelRegistered { get; private set; }
    public HotkeyGesture PanelKey { get; private set; } = HotkeyGesture.PanelDefault;
    public int RetentionDays { get; private set; }
    public bool ForgetSecrets { get; private set; } = true;
    public bool StartWithWindows { get; private set; }
    public bool ShowInTray { get; private set; } = true;
    public string OfferCode { get; private set; } = "";
    public string OfferStatus { get; private set; } = "";
    public long OfferExpiresAt => _offer?.ExpiresAt ?? 0;
    public string OfferQrPayload => _offer is null ? "" : SyncLinks.PairingLinkFor(_offer.ServerAddress, _offer.Code);
    public bool OfferAwaitingConfirmation { get; private set; }
    public bool OfferWaitingForDevice { get; private set; }
    public string JoinConfirmation { get; private set; } = "";
    public long JoinExpiresAt { get; private set; }

    public void Start(string[] args, UISettings ui)
    {
        _ui = ui;
        _queue = DispatcherQueue.GetForCurrentThread();
        ui.ColorValuesChanged += (_, _) => _queue.TryEnqueue(ApplyTheme);
        LoadSettings();
        LoadAccount();
        _anchor = new Window { Title = "Yank" };
        Chrome.Prepare(_anchor, WindowRole.Anchor);
        _anchor.AppWindow.Closing += (_, closing) =>
        {
            if (!Quitting)
            {
                closing.Cancel = true;
            }
        };
        _anchor.Activate();
        _hud = new HudWindow();
        _hud.Expired += DropUndo;
        _notifier = new Notifier(this, _queue);
        RestoreLeftoverLid();
        CleanSavedLeftovers();
        CleanMeetingAudio();
        StartCallWatch();
        StartDigestWatch();
        _panel = new PanelWindow(this);
        _menu = new MenuWindow(this);
        _yank = new YankWindow(this);
        _picker = new PickerWindow(this);
        _hook = new MessageHook(Chrome.Handle(_anchor), this, _queue);
        Lock.Changed += () =>
        {
            if (Lock.IsLocked)
            {
                CancelPendingShares();
                DropUndo();
                if (_offer is not null)
                {
                    CancelPairing();
                }
            }

            _panel.Refresh();
            RefreshJumpList();
            Changed?.Invoke();
        };
        _tray = new TrayIcon(_hook.Handle, ShowInTray);
        _tray.SetPaused(Paused);
        RegisterSavedHotkeys();
        var debounce = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(Metrics.SyncDelayMilliseconds) };
        debounce.Tick += (_, _) =>
        {
            debounce.Stop();
            SyncNow();
        };
        _debounce = debounce;
        var period = new DispatcherTimer { Interval = TimeSpan.FromSeconds(Metrics.SyncPeriodSeconds) };
        period.Tick += (_, _) =>
        {
            PruneOlderClips();
            SyncNow();
        };
        period.Start();
        PruneOlderClips();
        var index = new Thread(Index) { IsBackground = true, Name = "Yank.Index" };
        index.SetApartmentState(ApartmentState.STA);
        index.Start();
        if (WelcomePending)
        {
            _yank.ShowWelcome();
        }

        HandleActivation(string.Join('\n', args));
        RefreshJumpList();
    }

    public void ShowPanel()
    {
        if (WelcomePending && !_yank.IsVisible)
        {
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        RememberForeground();
        _menu.Hide();
        if (_panel.IsOpen)
        {
            _panel.Hide();
        }

        _panel.Show();
        _ = RefreshAgentSessionsAsync();
    }

    public void ShowSettings()
    {
        if (WelcomePending)
        {
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        _yank.ShowSettings();
    }

    public void LockNow()
    {
        CancelPendingShares();
        Lock.LockNow();
    }

    private bool RequireUnlocked(string message)
    {
        Lock.CheckIdleExpiry();
        if (!Lock.IsLocked)
        {
            return true;
        }

        ShowHud(message, undo: false);
        return false;
    }

    public async Task SetAppLockEnabledAsync(bool enabled, nint windowHandle)
    {
        if (!enabled)
        {
            var verified = await Lock.AuthenticateToDisableAsync(windowHandle);
            if (!verified)
            {
                Changed?.Invoke();
                return;
            }
        }

        Database.SetSetting(KeyAppLockEnabled, enabled ? "1" : "0");
        Lock.ApplySettings(enabled, Lock.Timeout);
    }

    private nint ActiveUnlockWindowHandle()
    {
        if (_panel.IsOpen)
        {
            return _panel.WindowHandle;
        }

        if (_yank.IsVisible)
        {
            return _yank.WindowHandle;
        }

        return _hook.Handle;
    }

    private void CancelPendingShares()
    {
        _shareCts?.Cancel();
        _shareCts?.Dispose();
        _shareCts = null;
    }

    public void HidePanels()
    {
        _panel.Hide();
        _menu.Hide();
        _picker.Hide();
    }

    private void ShowPage(PanelPageContent page)
    {
        Lock.CheckIdleExpiry();
        _menu.Hide();
        _picker.Hide();
        if (!_panel.IsOpen)
        {
            RememberForeground();
        }

        _panel.ShowPage(page);
    }

    public void FinishWelcome()
    {
        Database.SetSetting(KeyWelcome, "1");
        _yank.Hide();
    }

    public void HandleActivation(string text)
    {
        if (Quitting)
        {
            return;
        }

        var lines = text.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (lines.Length == 0)
        {
            if (!WelcomePending)
            {
                ShowPanel();
            }

            return;
        }

        foreach (var line in lines)
        {
            if (line == "pause")
            {
                TogglePause();
            }
            else if (line.StartsWith("clip:", StringComparison.Ordinal))
            {
                var clip = Database.FindClip(line["clip:".Length..]);
                if (clip is not null && !clip.Deleted)
                {
                    RememberForeground();
                    PasteClip(clip, plain: false);
                }
            }
        }
    }

    public void OnHotkey(int id)
    {
        if (id == HotkeyPanel)
        {
            if (_panel.IsOpen)
            {
                _panel.Hide();
            }
            else if (!BeginHold())
            {
                ShowPanel();
            }
        }
        else if (id == HotkeySettings)
        {
            ShowSettings();
        }
        else if (id == HotkeyPastePlain)
        {
            Run("pastePlainText");
        }
        else if (id == HotkeySaveToLibrary)
        {
            Run("save");
        }
        else if (id >= HotkeyCommandBase && id - HotkeyCommandBase < CommandCatalog.GlobalKeyed.Count)
        {
            Run(CommandCatalog.GlobalKeyed[id - HotkeyCommandBase].Id);
        }
    }

    public void OnTray(int message)
    {
        var alt = (Native.GetAsyncKeyState(Native.VkMenu) & 0x8000) != 0;
        if (message is Native.WmLButtonUp or Native.WmLButtonDblClk)
        {
            if (alt)
            {
                TogglePause();
            }
            else if (_panel.IsOpen)
            {
                _panel.Hide();
            }
            else
            {
                ShowPanel();
            }

            return;
        }

        if (message is Native.WmRButtonUp or Native.WmContextMenu)
        {
            Native.GetCursorPos(out var cursor);
            _panel.Hide();
            _menu.Show(cursor.X, cursor.Y);
        }
    }

    public void OnToast(string id)
    {
        if (id == "awake")
        {
            KeepAwake(_awakeFor ?? TimeSpan.FromHours(1));
        }
        else if (id == "sleep")
        {
            AllowSleep();
        }
        else if (id == MeetingToast && _meeting is null)
        {
            ToggleMeeting();
        }
    }

    public void TogglePause()
    {
        Paused = !Paused;
        Database.SetSetting(KeyPaused, Paused ? "1" : "0");
        _tray.SetPaused(Paused);
        RefreshJumpList();
        Changed?.Invoke();
    }

    public void PasteSequence()
    {
        if (!RequireUnlocked("Unlock Yank to paste your clips."))
        {
            return;
        }

        var recent = Clips().Where(clip => clip.Kind is "text" or "link").Take(Metrics.SequenceCount);
        var text = string.Join('\n', recent.Select(clip => Database.FindClip(clip.Id)?.FullText).OfType<string>());
        if (text.Length == 0)
        {
            ShowHud("There is no text to paste.", undo: false);
            return;
        }

        RememberForeground();
        PasteText(text);
    }

    public void Quit()
    {
        if (Quitting)
        {
            return;
        }

        Quitting = true;
        _pairing?.Cancel();
        _syncCts?.Cancel();
        _debounce.Stop();
        Lock.Stop();
        EndAwake();
        FlushNote();
        EndSpeech();
        EndLan();
        EndVoiceMemo();
        StopVoice();
        foreach (var id in new[] { HotkeyPanel, HotkeySettings, HotkeyPastePlain, HotkeySaveToLibrary }.Concat(Enumerable.Range(HotkeyCommandBase, CommandCatalog.GlobalKeyed.Count)))
        {
            Native.UnregisterHotKey(_hook.Handle, id);
        }

        _tray.Remove();
        _hook.Stop();
        _client?.Dispose();
        _privateSync.Dispose();
        _deviceKeys.Dispose();
        Database.Dispose();
        Application.Current.Exit();
    }

    public IReadOnlyList<Entry> Search(string text)
    {
        _panelQuery = text;
        Lock.CheckIdleExpiry();
        var found = PanelSearch.Query(Snapshot(), text);
        if (!Lock.IsLocked || text.Trim().Length != 0 || !Database.HasLiveClips())
        {
            return found;
        }

        var withLocked = new List<Entry>(found.Count + 1)
        {
            new()
            {
                Id = "applock:clips",
                Kind = EntryKind.Command,
                Group = ResultGroup.Clips,
                Title = "Locked clips",
                Detail = "Unlock",
                Icon = RowIcon.Command,
                Payload = "applock.unlock",
                Section = PanelSearch.SectionRecent,
            },
        };
        withLocked.AddRange(found);
        return withLocked;
    }

    public string PreviewText(Entry entry)
    {
        if (Lock.IsLocked)
        {
            return "";
        }

        if (entry.Kind == EntryKind.Snippet)
        {
            return Database.FindSnippet(entry.Payload) is { Deleted: false } snippet ? snippet.Body : "";
        }

        if (entry.Kind == EntryKind.Saved)
        {
            return SavedPreview(entry.Payload);
        }

        if (entry.Kind != EntryKind.Clip || Database.FindClip(entry.Payload) is not { Deleted: false } clip)
        {
            return "";
        }

        return clip.Kind switch
        {
            "image" => string.IsNullOrEmpty(clip.OcrText) ? clip.Title : clip.OcrText,
            "files" => clip.Body,
            _ => clip.FullText,
        };
    }

    public void Activate(Entry entry, bool reveal, bool plain)
    {
        try
        {
            if (entry.Kind == EntryKind.Command && entry.Payload == "applock.unlock")
            {
                _ = Lock.UnlockAsync(ActiveUnlockWindowHandle(), "Unlock Yank to view your clips");
                return;
            }

            if (Lock.IsLocked && entry.Kind is EntryKind.Clip or EntryKind.Snippet or EntryKind.Saved)
            {
                _ = Lock.UnlockAsync(ActiveUnlockWindowHandle(), "Unlock Yank to view your clips");
                return;
            }

            Lock.RecordActivity();
            Database.NoteUse(entry.Id, NowSeconds());
            switch (entry.Kind)
            {
                case EntryKind.Clip:
                    var clip = Database.FindClip(entry.Payload);
                    if (clip is null || clip.Deleted)
                    {
                        return;
                    }

                    if (reveal && clip.Kind == "files")
                    {
                        Reveal(FirstPath(clip));
                        HidePanels();
                    }
                    else
                    {
                        PasteClip(clip, plain);
                    }

                    return;
                case EntryKind.Snippet:
                    var snippet = Database.FindSnippet(entry.Payload);
                    if (snippet is not null && !snippet.Deleted)
                    {
                        PasteSaved(snippet, entry.Argument);
                    }

                    return;
                case EntryKind.Saved:
                    OpenSaved(entry.Payload, reveal);
                    return;
                case EntryKind.Calculation:
                    PasteText(entry.Payload);
                    return;
                case EntryKind.File:
                    if (reveal)
                    {
                        Reveal(entry.Payload);
                    }
                    else
                    {
                        Open(entry.Payload);
                    }

                    HidePanels();
                    return;
                case EntryKind.Application:
                    Open(entry.Payload);
                    HidePanels();
                    return;
                case EntryKind.Command:
                    Run(entry.Payload, _panelQuery);
                    return;
                case EntryKind.Ask:
                    AskAgent(entry.Payload);
                    return;
                case EntryKind.Digest:
                    DismissDigest();
                    ShowDigestCard(BuildDigest());
                    return;
                case EntryKind.AskLibrary:
                    _ = AskLibraryAsync(entry.Payload);
                    return;
                case EntryKind.Web:
                    Open("https://www.bing.com/search?q=" + Uri.EscapeDataString(entry.Payload));
                    HidePanels();
                    return;
            }
        }
        catch (Exception ex)
        {
            Log.Write("Open", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void PasteSaved(SnippetRecord snippet, string argument)
    {
        if (SavedText.Opens(snippet))
        {
            Open(SavedText.Fill(snippet.Body, argument, forAddress: true));
            HidePanels();
            return;
        }

        PasteText(SavedText.Fill(snippet.Body, argument, forAddress: false));
    }

    /// Any clip that is not already pinned can be saved to the library.
    public bool CanSave(Entry entry)
    {
        var clip = entry.Kind == EntryKind.Clip ? Database.FindClip(entry.Payload) : null;
        return clip is { Pinned: false, Deleted: false, Kind: "text" or "link" or "image" or "files" };
    }

    public IReadOnlyList<RowAction> Actions(Entry entry, Action save)
    {
        var actions = new List<RowAction>();
        var clip = entry.Kind == EntryKind.Clip ? Database.FindClip(entry.Payload) : null;
        var textClip = clip is not null && clip.Kind is "text" or "link" ? clip : null;
        if (entry.Kind is EntryKind.Clip or EntryKind.Snippet or EntryKind.Calculation)
        {
            actions.Add(new RowAction { Title = "Paste", Accelerator = "Enter", Run = () => Activate(entry, false, false) });
            actions.Add(new RowAction { Title = "Paste as plain text", Accelerator = "Shift+Enter", Run = () => Activate(entry, false, true) });
        }
        else if (entry.Kind != EntryKind.Saved)
        {
            actions.Add(new RowAction { Title = "Open", Accelerator = "Enter", Run = () => Activate(entry, false, false) });
        }

        if (entry.Kind is EntryKind.Ask or EntryKind.AskLibrary)
        {
            foreach (var other in AgentChoices().Where(tool => tool != ChosenAgent))
            {
                var choice = other;
                actions.Add(entry.Kind == EntryKind.Ask
                    ? new RowAction { Title = "Ask " + choice.Title, Run = () => AskAgent(entry.Payload, choice) }
                    : new RowAction { Title = "Ask my library with " + choice.Title, Run = () => _ = AskLibraryAsync(entry.Payload, choice) });
            }
        }

        var copyText = textClip?.FullText ?? (entry.Kind == EntryKind.Snippet ? Database.FindSnippet(entry.Payload)?.Body : null);
        if (!string.IsNullOrEmpty(copyText))
        {
            actions.Add(new RowAction { Title = "Copy", Run = () => CopyAndSay(copyText) });
        }

        if (textClip is { Pinned: true })
        {
            actions.Add(new RowAction { Title = "Remove from Saved", Run = () => RemoveFromSaved(entry) });
        }
        else if (CanSave(entry))
        {
            actions.Add(new RowAction { Title = "Save", Accelerator = "Ctrl+S", Run = () => SaveClipNow(entry) });
        }

        if (clip is not null && HasAccount && CanShare(clip))
        {
            actions.Add(new RowAction { Title = "Share link", Run = () => Share(clip, TimeSpan.FromDays(ShareDefaultDays), true) });
        }

        if (textClip is not null)
        {
            actions.Add(new RowAction { Title = "Translate", Run = () => TranslateText(textClip.FullText) });
        }

        if (entry.Kind == EntryKind.File || clip?.Kind == "files")
        {
            actions.Add(new RowAction { Title = "Show in File Explorer", Accelerator = "Ctrl+Enter", Run = () => Activate(entry, true, false) });
            var path = entry.Kind == EntryKind.File ? entry.Payload : FirstPath(clip!);
            actions.Add(new RowAction { Title = "Copy path", Accelerator = "Ctrl+Shift+C", Run = () => CopyText(path, false) });
        }

        if (clip is not null)
        {
            foreach (var agent in HandOffAgents)
            {
                var target = agent;
                actions.Add(new RowAction { Title = "Send to " + target.Title, Run = () => HandOff(clip, target) });
            }
        }

        if (entry.Kind is EntryKind.Clip or EntryKind.Snippet)
        {
            actions.Add(new RowAction { Title = "Delete", Accelerator = "Shift+Del", Danger = true, Run = () => DeleteEntry(entry) });
        }

        if (entry.Kind == EntryKind.Saved)
        {
            AddSavedActions(actions, entry, save);
        }

        if (entry.Kind == EntryKind.Digest)
        {
            actions.Add(new RowAction { Title = "Dismiss", Run = DismissDigest });
        }
        else if (entry.Kind == EntryKind.Saved && entry.Section == PanelSearch.SectionMorning)
        {
            actions.Add(new RowAction { Title = "Dismiss", Run = () => DismissResurfaced(entry.Payload) });
        }

        return actions;
    }

    private void CopyAndSay(string text)
    {
        CopyText(text, false);
        ShowHud("Copied", undo: false);
    }

    public void Run(string commandId, string query = "")
    {
        switch (commandId)
        {
            case CommandCatalog.SettingsId:
                HidePanels();
                ShowSettings();
                break;
            case CommandCatalog.PauseId:
                TogglePause();
                break;
            case CommandCatalog.SequenceId:
                PasteSequence();
                break;
            case "pastePlainText":
                PastePlainText();
                break;
            case "cleanLink":
                CleanLinkOnClipboard();
                break;
            case "emptyClipboardLater":
                EmptyClipboardSoon();
                break;
            case "captureArea":
                CaptureArea();
                break;
            case "grabText":
                GrabText();
                break;
            case "readQR":
                ReadQrCode();
                break;
            case "pickColour":
                PickColour();
                break;
            case "note":
                NewNote();
                break;
            case "save":
                SaveToLibrary();
                break;
            case "readAloud":
                ReadSelectionAloud();
                break;
            case "digest":
                ShowDigestNow();
                break;
            case "meeting":
                if (_meeting is not null)
                {
                    ShowLiveMeeting();
                }
                else
                {
                    ToggleMeeting();
                }

                break;
            case "dictate":
                ToggleDictation();
                break;
            case "voiceMemo":
                ToggleVoiceMemo();
                break;
            case "pasteLastDictation":
                PasteLastDictation();
                break;
            case "translate":
                TranslateText(query.Trim());
                break;
            case "awakeOneHour":
                KeepAwake(TimeSpan.FromHours(1));
                break;
            case "awakeThreeHours":
                KeepAwake(TimeSpan.FromHours(3));
                break;
            case "awakeIndefinitely":
                KeepAwake(null);
                break;
            case "allowSleep":
                AllowSleep();
                break;
            case "keepAwakeForAgents":
                _ = KeepAwakeForAgentsAsync();
                break;
            case "keepAwakeUntilCommandEnds":
                ShowAwakeSettings();
                break;
            case "handOffToAgent":
                HandOffNewestClip();
                break;
            default:
                if (!TryRunLayout(commandId))
                {
                    ShowHud("That command is not available.", undo: false);
                }

                break;
        }
    }

    public void DeleteEntry(Entry entry)
    {
        var now = NowMillis();
        if (entry.Kind == EntryKind.Clip)
        {
            var clip = Database.FindClip(entry.Payload);
            if (clip is null || clip.Deleted)
            {
                return;
            }

            var snapshot = clip.Clone();
            clip.ApplyTombstone(now);
            Database.SaveLocalClip(clip, ActiveScope);
            _pendingDeletedClips.Add(snapshot);
            _lastDeletedTitle = ShortTitle(entry.Title);
            ArmPendingDeletionUndo();
        }
        else if (entry.Kind == EntryKind.Saved)
        {
            DeleteSaved(entry);
            return;
        }
        else if (entry.Kind == EntryKind.Snippet)
        {
            var snippet = Database.FindSnippet(entry.Payload);
            if (snippet is null || snippet.Deleted)
            {
                return;
            }

            var snapshot = snippet.Clone();
            Database.DeleteSnippet(snippet.Id, now, ActiveScope);
            _pendingDeletedSnippets.Add(snapshot);
            _lastDeletedTitle = ShortTitle(entry.Title);
            ArmPendingDeletionUndo();
        }

        AfterLocalChange();
    }

    private static string ShortTitle(string title) =>
        title.Length > ToastTitleChars ? title[..ToastTitleChars] + "…" : title;

    private void ArmPendingDeletionUndo()
    {
        var count = _pendingDeletedClips.Count + _pendingDeletedSnippets.Count;
        if (count == 0)
        {
            return;
        }

        var undoLabel = count == 1
            ? $"Deleted “{_lastDeletedTitle}”"
            : $"{count.ToString(CultureInfo.InvariantCulture)} clips deleted";
        var scope = _pendingDeletedClips.Count > 0 ? UndoScope.Clip : UndoScope.Snippet;
        ArmUndo(undoLabel, scope, RestorePendingDeletions);
    }

    private void RestorePendingDeletions()
    {
        if (_pendingDeletedClips.Count == 0 && _pendingDeletedSnippets.Count == 0)
        {
            return;
        }

        var clips = _pendingDeletedClips.OrderBy(item => item.Created).ToArray();
        var snippets = _pendingDeletedSnippets.ToArray();
        var baseTime = NowMillis();
        var deviceOrigin = clips.Length > 0 ? SyncCrypto.Hex(Database.DeviceId()) : "";
        var restoredClips = new ClipRecord[clips.Length];
        for (var i = 0; i < clips.Length; i++)
        {
            var item = clips[i];
            var restoredAt = baseTime + i;
            restoredClips[i] = new ClipRecord
            {
                Id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize)),
                Kind = item.Kind,
                Title = item.Title,
                Body = item.Body,
                SourceApp = item.SourceApp,
                Created = restoredAt,
                Changed = restoredAt,
                Pinned = item.Pinned,
                PinnedAt = item.Pinned ? restoredAt : 0,
                Bookmarked = item.Bookmarked,
                BookmarkedAt = item.Bookmarked ? restoredAt : 0,
                TagsJson = item.TagsJson,
                TagsAt = restoredAt,
                FilePath = item.FilePath,
                Image = item.Image is null ? null : (byte[])item.Image.Clone(),
                TextBlob = item.TextBlob is null ? null : (byte[])item.TextBlob.Clone(),
                HasRichContent = item.HasRichContent,
                OcrText = item.OcrText,
                IsTruncated = item.IsTruncated,
                OriginalSizeBytes = item.OriginalSizeBytes,
                SearchIndex = item.SearchIndex,
                AiTagsJson = item.AiTagsJson,
                AiTitle = item.AiTitle,
                AiEnrichedAt = item.AiEnrichedAt,
                DeviceOrigin = deviceOrigin,
                DeviceName = DeviceNames.Normalize(null),
                SourceJson = item.SourceJson,
                ExtrasJson = item.ExtrasJson,
                FromInbox = item.FromInbox,
                InboxSource = item.InboxSource,
            };
        }

        var restoredSnippets = new SnippetRecord[snippets.Length];
        for (var i = 0; i < snippets.Length; i++)
        {
            var restored = snippets[i].Clone();
            var restoredAt = NowMillis();
            restored.Deleted = false;
            restored.DeletedChangedAt = restoredAt;
            restored.NameChangedAt = restoredAt;
            restored.TextChangedAt = restoredAt;
            restored.KeywordChangedAt = restoredAt;
            restoredSnippets[i] = restored;
        }

        Database.SaveLocalBatch(restoredClips, restoredSnippets, ActiveScope);
        _pendingDeletedClips.Clear();
        _pendingDeletedSnippets.Clear();
        try
        {
            AfterLocalChange();
        }
        catch (Exception ex)
        {
            Log.Write("Undo refresh", ex);
        }
    }

    public void RemoveFromSaved(Entry entry)
    {
        var clip = Database.FindClip(entry.Payload);
        if (clip is null || clip.Deleted || !clip.Pinned)
        {
            return;
        }

        var now = NowMillis();
        clip.Pinned = false;
        clip.PinnedAt = now;
        clip.Changed = now;
        Database.SaveLocalClip(clip, ActiveScope);
        ArmUndo("Removed from Saved", UndoScope.Clip, () =>
        {
            var current = Database.FindClip(clip.Id);
            if (current is null || current.Deleted)
            {
                return;
            }

            var undoAt = NowMillis();
            current.Pinned = true;
            current.PinnedAt = undoAt;
            current.Changed = undoAt;
            Database.SaveLocalClip(current, ActiveScope);
            AfterLocalChange();
        });
        AfterLocalChange();
    }

    public void Undo()
    {
        if (!RequireUnlocked("Unlock Yank to undo."))
        {
            return;
        }

        var action = _undo;
        if (action is null)
        {
            return;
        }

        try
        {
            action();
        }
        catch (Exception ex)
        {
            Log.Write("Undo", ex);
            _hud.ShowUndoError("Could not undo.");
            return;
        }

        if (ReferenceEquals(_undo, action))
        {
            _undo = null;
            _undoScope = UndoScope.None;
            _hud.Hide();
        }
    }

    private void DropUndo()
    {
        _pendingDeletedClips.Clear();
        _pendingDeletedSnippets.Clear();
        _undoScope = UndoScope.None;
        if (_undo is null)
        {
            return;
        }

        _undo = null;
        _hud.ClearUndo();
    }

    private void InvalidateClipUndo()
    {
        _pendingDeletedClips.Clear();
        if (_pendingDeletedSnippets.Count > 0)
        {
            ArmPendingDeletionUndo();
            return;
        }

        if (_undoScope != UndoScope.Clip)
        {
            return;
        }

        _undo = null;
        _undoScope = UndoScope.None;
        _hud.ClearUndo();
    }

    public void ShowHud(string label, bool undo) => _hud.Show(label, undo ? Undo : null);

    public bool SetPanelKey(HotkeyGesture gesture)
    {
        var previous = PanelKey;
        var previousRegistered = PanelRegistered;
        if (!TryRegister(HotkeyPanel, gesture))
        {
            PanelRegistered = previousRegistered && TryRegister(HotkeyPanel, previous);
            if (!PanelRegistered && gesture.Text == HotkeyGesture.PanelDefault.Text)
            {
                PanelKey = gesture;
                Database.SetSetting(KeyPanel, gesture.Text);
            }

            Changed?.Invoke();
            ShowHud("Windows is using " + gesture.Text + ".", undo: false);
            return false;
        }

        PanelKey = gesture;
        PanelRegistered = true;
        Database.SetSetting(KeyPanel, gesture.Text);
        Changed?.Invoke();
        return true;
    }

    public void SetStartWithWindows(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunPath);
            if (enabled)
            {
                var path = Environment.ProcessPath ?? throw new InvalidOperationException("Yank could not find its own program.");
                key.SetValue(RunValue, "\"" + path + "\"");
            }
            else if (key.GetValue(RunValue) is not null)
            {
                key.DeleteValue(RunValue, throwOnMissingValue: false);
            }

            StartWithWindows = enabled;
            Database.SetSetting(KeyStartup, enabled ? "1" : "0");
            Changed?.Invoke();
        }
        catch (Exception ex)
        {
            Log.Write("Startup", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    public void SetShowInTray(bool visible)
    {
        ShowInTray = visible;
        Database.SetSetting(KeyShowInTray, visible ? "1" : "0");
        _tray.SetVisible(visible);
        Changed?.Invoke();
    }

    public int CountOlderClips(int days) =>
        days <= 0 ? 0 : Database.CountClipsOlderThan(NowMillis() - days * 86_400_000L);

    public void SetRetentionDays(int days)
    {
        RetentionDays = RetentionChoices.Contains(days) ? days : 0;
        Database.SetSetting(KeyRetention, RetentionDays.ToString(CultureInfo.InvariantCulture));
        Database.SetSetting(KeepFor.ChosenAtKey, NowMillis().ToString(CultureInfo.InvariantCulture));
        PruneOlderClips();
        AfterLocalChange();
    }

    public void ClearClipboardHistory()
    {
        if (!RequireUnlocked("Unlock Yank to clear clipboard history."))
        {
            return;
        }

        var synced = HasAccount;
        Database.ClearAllClips(ActiveScope);
        InvalidateClipUndo();
        AfterLocalChange();
        ShowHud(synced ? "Clipboard history cleared on all devices." : "Clipboard history cleared.", undo: false);
    }

    public void ClearSyncError()
    {
        if (SyncError.Length == 0)
        {
            return;
        }

        SyncError = "";
        Changed?.Invoke();
    }

    private void PruneOlderClips()
    {
        if (RetentionDays <= 0)
        {
            return;
        }

        var cutoff = NowMillis() - RetentionDays * 86_400_000L;
        var pruned = Database.PruneOlderThan(cutoff, ActiveScope) + SavedItems.DeleteExpiredFileClips(cutoff);
        if (pruned > 0)
        {
            ScheduleSync();
            RefreshOpen();
            RefreshJumpList();
        }
    }

    public void SetForgetSecrets(bool enabled)
    {
        ForgetSecrets = enabled;
        Database.SetSetting(KeyForgetSecrets, enabled ? "1" : "0");
        Changed?.Invoke();
    }

    public IReadOnlyList<string> Excluded() => Database.ExcludedApps();

    public void AddExcluded(string name)
    {
        var trimmed = name.Trim();
        if (trimmed.Length == 0)
        {
            return;
        }

        Database.AddExcludedApp(trimmed);
        Changed?.Invoke();
    }

    public void RemoveExcluded(string name)
    {
        Database.RemoveExcludedApp(name);
        Changed?.Invoke();
    }

    public SyncProvider? SuggestedSyncProvider(string text)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return PrivateSyncTransport.IsAvailable(SyncProvider.Cloudflare) ? SyncProvider.Cloudflare : null;
        }

        var (server, hint) = SyncLinks.Parse(text) switch
        {
            InviteLink invite => (invite.ServerAddress, invite.Network),
            PairingLink pairing => (pairing.ServerAddress, null),
            _ => (SyncLinks.ParseRecoveryNote(text)?.ServerAddress, null),
        };
        if (server is null)
        {
            return null;
        }

        try
        {
            return _privateSync.ResolveProvider(new Uri(server), hint, selected: null);
        }
        catch (HttpRequestException)
        {
            // Connect reports the validation error when the person submits the form.
            return null;
        }
    }

    /// <summary>Connects with an invite, a pairing link, a saved recovery key or Cloudflare discovery.</summary>
    public void Connect(string text, SyncProvider? selected, string cloudflareClientId)
    {
        if (SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        SyncProvider ResolveProvider(string server, string? hint)
        {
            var provider = _privateSync.ResolveProvider(new Uri(server), hint, selected);
            if (provider == SyncProvider.Cloudflare)
            {
                _privateSync.SaveCloudflareClientId(cloudflareClientId);
            }

            return provider;
        }

        try
        {
            if (string.IsNullOrWhiteSpace(text) && (selected ?? SuggestedSyncProvider(text)) == SyncProvider.Cloudflare)
            {
                _privateSync.SaveCloudflareClientId(cloudflareClientId);
                _ = CreateAccountAsync(null, SyncProvider.Cloudflare);
                return;
            }

            if (SyncLinks.ParseRecoveryNote(text) is { } note)
            {
                var provider = ResolveProvider(note.ServerAddress, null);
                _ = RecoveryAsync(note.ServerAddress, note.Key, provider);
                return;
            }

            switch (SyncLinks.Parse(text))
            {
                case InviteLink invite:
                    var inviteProvider = ResolveProvider(invite.ServerAddress, invite.Network);
                    _ = CreateAccountAsync(invite, inviteProvider);
                    return;
                case PairingLink pairing:
                    var pairProvider = ResolveProvider(pairing.ServerAddress, null);
                    _ = JoinAsync(pairing, pairProvider);
                    return;
                default:
                    SyncError = ConnectNotRecognised;
                    break;
            }
        }
        catch (HttpRequestException ex)
        {
            SyncError = ex.Message;
        }

        Changed?.Invoke();
    }

    public async Task ReconnectPrivateSyncAsync(string cloudflareClientId)
    {
        if (SyncBusy || !RequireUnlocked(SyncLockedMessage) || !SyncNeedsAttention || SavedPrivateProvider is not { } provider)
        {
            return;
        }

        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        var token = _syncCts?.Token ?? CancellationToken.None;
        try
        {
            if (provider == SyncProvider.Cloudflare)
            {
                _privateSync.SaveCloudflareClientId(cloudflareClientId);
            }

            await _privateSync.ReconnectAsync(new Uri(Server), provider, token);
            SyncNow();
        }
        catch (OperationCanceledException)
        {
            // Sync was turned off or Yank is exiting.
        }
        catch (HttpRequestException ex)
        {
            SyncError = ex.Message;
        }
        finally
        {
            SyncBusy = false;
            if (!Quitting)
            {
                Changed?.Invoke();
            }
        }
    }

    public bool CopyRecoveryKey()
    {
        if (RecoveryKey is not string recovery || !RequireUnlocked("Unlock Yank to copy your recovery key."))
        {
            return false;
        }

        return CopyTextSafe(SyncLinks.RecoveryNoteFor(Server, recovery), excludeFromHistory: true);
    }

    public bool CopyTextSafe(string text, bool excludeFromHistory)
    {
        try
        {
            CopyText(text, excludeFromHistory);
            return true;
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
            return false;
        }
    }

    public void BeginOffer(string server) =>
        StartOffer(() => Pairing.CreateOffer(server.Length == 0 ? Server : server, NowSeconds(), _serverPairsWithoutTyping));

    /// <summary>Answers the code that a new device shows, from the link the person pasted.</summary>
    public void BeginScannedOffer(string text)
    {
        if (SyncLinks.Parse(text) is not PairingLink link)
        {
            FailOffer("That is not a pairing link.");
            return;
        }

        if (link.ServerAddress != ServerAddress.Canonical(Server))
        {
            FailOffer("That code is for a different server.");
            return;
        }

        StartOffer(() => Pairing.CreateScannedOffer(link.Code, link.ServerAddress, NowSeconds()));
    }

    /// <summary>Shows why a pasted link was not used and keeps the code that is on offer.</summary>
    private void FailOffer(string problem)
    {
        SyncError = problem;
        Changed?.Invoke();
    }

    private void StartOffer(Func<PairingOffer> make)
    {
        if (!RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        if (_keys is null)
        {
            ShowHud("Create an account before pairing a device.", undo: false);
            return;
        }

        CancelPairing();
        SyncError = "";
        try
        {
            var offer = make();
            var keys = Pairing.KeysFor(offer.Commitment);
            if (Database.IsPairingConsumed("offer", SyncCrypto.Hex(keys.Id), NowSeconds()))
            {
                throw new InvalidOperationException("That pairing code has already been used.");
            }

            _offer = offer;
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            SyncError = ex.Message;
            Changed?.Invoke();
            return;
        }

        OfferCode = _offer.Code;
        OfferStatus = "Waiting for the other device";
        OfferAwaitingConfirmation = false;
        OfferWaitingForDevice = false;
        OfferPairingTwo = Pairing.IsPairingTwo(_offer.Capability);
        OfferScanned = Pairing.IsScannedCode(_offer.Capability);
        _pairing = new CancellationTokenSource(TimeSpan.FromMinutes(PairingMinutes));
        _ = OfferPairingTwo ? PollOfferTwo(_offer, _pairing.Token) : PollOffer(_offer, _pairing.Token);
        Changed?.Invoke();
    }

    public void ApproveOffer(string confirmation)
    {
        if (_offer is null || _keys is null || OfferWaitingForDevice || SyncBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        SyncError = "";
        SyncBusy = true;
        Changed?.Invoke();
        var token = _pairing?.Token ?? CancellationToken.None;
        _ = SendOfferAsync(_offer, confirmation, token);
    }

    public void CancelPairing()
    {
        _pairing?.Cancel();
        _pairing?.Dispose();
        _pairing = null;
        _offer = null;
        OfferCode = "";
        OfferStatus = "";
        OfferAwaitingConfirmation = false;
        OfferWaitingForDevice = false;
        JoinConfirmation = "";
        JoinExpiresAt = 0;
        ResetPairingTwo();
        SyncBusy = false;
        SyncError = "";
        Changed?.Invoke();
    }

    public void SyncNow()
    {
        if (_engine is null || _client is null || _syncing || Quitting)
        {
            return;
        }

        _syncing = true;
        Changed?.Invoke();
        var engine = _engine;
        var generation = _accountGeneration;
        var token = _syncCts?.Token ?? CancellationToken.None;
        var client = _client;
        _ = Task.Run(async () =>
        {
            try
            {
                if (await MaintainKeysAsync(client, engine, generation, token).ConfigureAwait(false) is { } rotatedKeys)
                {
                    _queue.TryEnqueue(() =>
                    {
                        if (generation == _accountGeneration)
                        {
                            AdoptKeys(rotatedKeys);
                            SyncNow();
                        }
                    });
                    return;
                }

                var result = await engine.SyncOnceAsync(token).ConfigureAwait(false);
                var (listed, info, tokens) = await ReadServerDevicesAsync(client, token).ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    if (generation != _accountGeneration)
                    {
                        return;
                    }

                    _syncing = false;
                    if (_serverEndedAccount)
                    {
                        _serverEndedAccount = false;
                        UpdateLan();
                    }
                    Database.DeleteSetting(KeyRetired);
                    _serverDevices = listed ?? _serverDevices;
                    _inboxTokens = tokens ?? _inboxTokens;
                    if (info is not null)
                    {
                        _serverMaxWaitSeconds = info.MaxWaitSeconds;
                        _serverRotatesKeys = info.RotatesKeys && info.ListsDevices;
                        _serverPairsWithoutTyping = info.PairsWithoutTyping;
                    }

                    if (result.Issues.Count > 0)
                    {
                        foreach (var issue in result.Issues)
                        {
                            Log.Write("Sync", new InvalidOperationException(issue));
                        }

                        SyncNeedsAttention = true;
                    }
                    else
                    {
                        SyncNeedsAttention = false;
                    }

                    ReportVoiceMemoSyncIssues(result.Issues);
                    _deviceNames = null;
                    ForgetDigest();
                    TypePhoneText();
                    WatchForPhones();
                    LoadRetention();
                    PruneOlderClips();
                    MigratePinned();
                    RefreshOpen();
                    RefreshJumpList();
                    Changed?.Invoke();
                });
            }
            catch (OperationCanceledException)
            {
                _queue.TryEnqueue(() =>
                {
                    if (generation == _accountGeneration)
                    {
                        _syncing = false;
                    }
                });
            }
            catch (Exception ex)
            {
                if (!Quitting)
                {
                    Log.Write("Sync", ex);
                }

                _queue.TryEnqueue(() =>
                {
                    if (generation != _accountGeneration)
                    {
                        return;
                    }

                    _syncing = false;
                    if (ex is AccountUnknownException)
                    {
                        _serverEndedAccount = true;
                        MarkRetired();
                    }

                    if (!Quitting)
                    {
                        SyncNeedsAttention = true;
                        Changed?.Invoke();
                    }
                });
            }
        });
    }

    /// <summary>
    /// The server no longer knows this PC, which a removal looks like, but so does a restored or misrouted server. The retirement is
    /// stored, so the next start still says the PC was removed, and the grants are let go. The key chain, the wrap secret and the
    /// recovery key not yet saved stay until the person disconnects or pairs again, because they may be the only copy of the account.
    /// </summary>
    private void MarkRetired()
    {
        StopLan();
        Database.SetSetting(KeyRetired, "1");
        try
        {
            _grants.EndAccount();
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException)
        {
            Log.Write("Sync", ex);
        }
    }

    public void RecoverySaved()
    {
        ClearPendingRecovery();
        Database.SetSetting(KeyRecoverySeen, "1");
        Changed?.Invoke();
    }

    public void ForgetServer()
    {
        if (!RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        var oldScope = ActiveScope;
        CancelPairing();
        CancelActiveSync();
        if (oldScope.Length > 0)
        {
            Database.ClearPendingForScope(oldScope);
        }

        var server = Server;
        if (server.Length == 0)
        {
            var stored = Database.GetSetting(KeyServer);
            if (!string.IsNullOrEmpty(stored))
            {
                server = stored;
            }
        }

        if (!_serverEndedAccount)
        {
            TryRevokeGrant(server);
        }

        _serverEndedAccount = false;
        _client?.Dispose();
        _client = null;
        _engine = null;
        _keys = null;
        _serverDevices = null;
        _inboxTokens = [];
        EmailKeysToShow = null;
        Server = "";
        SyncNeedsAttention = false;
        try
        {
            _grants.EndAccount();
            ClearPendingSeed();
            ClearPendingRecovery();
            Database.DeleteSetting(KeyPendingChain);
            Database.DeleteSetting(KeyWrapSecret);
            if (server.Length > 0)
            {
                _deviceKeys.Delete(server);
            }
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException)
        {
            Log.Write("Sync", ex);
        }

        Database.DeleteSetting(KeyProtected);
        Database.DeleteSetting(KeyServer);
        Database.DeleteSetting(KeyRetired);
        Database.DeleteSetting(KeyRecoverySeen);
        Changed?.Invoke();
    }

    private void TryRevokeGrant(string server)
    {
        if (_keys is null || server.Length == 0)
        {
            return;
        }

        SyncClient? temporary = null;
        SyncClient client;
        var existing = _client;
        if (existing is not null)
        {
            client = existing;
        }
        else
        {
            try
            {
                client = OpenAccountClient(server, _keys);
                temporary = client;
            }
            catch (Exception ex)
            {
                Log.Write("Sync", ex);
                return;
            }
        }

        try
        {
            Task.Run(() => client.RevokeOwnGrant(CancellationToken.None)).GetAwaiter().GetResult();
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
        }
        finally
        {
            temporary?.Dispose();
        }
    }

    // The device list is a convenience: when the server cannot be reached the rows come from the encrypted list.
    private static async Task<(ServerDeviceList? Listed, ServerInfo? Info, IReadOnlyList<InboxTokenInfo>? Tokens)> ReadServerDevicesAsync(SyncClient client, CancellationToken token)
    {
        try
        {
            var info = await client.Info(token).ConfigureAwait(false);
            var listed = await client.ListDevices(token).ConfigureAwait(false);
            var tokens = await client.ListInboxTokens(token).ConfigureAwait(false);
            return (listed, info, tokens);
        }
        catch (Exception ex) when (ex is SyncException or HttpRequestException)
        {
            Log.Write("Devices", ex);
            return (null, null, null);
        }
    }

    /// <summary>The devices the server lists, or null before it has been asked or while it cannot be reached.</summary>
    public IReadOnlyList<ListedDevice>? ListedDevices()
    {
        if (_serverDevices is not { } listed)
        {
            return null;
        }

        var platformsByName = PairedDevices().GroupBy(device => device.Name).ToDictionary(group => group.Key, group => group.First().Platform);
        return listed.Devices
            .Select(device => new ListedDevice(
                device.Id,
                device.Name.Length == 0 ? "Device" : device.Name,
                device.Kind == BrowserKind ? "web" : platformsByName.GetValueOrDefault(device.Name, ""),
                device.Current,
                device.LastSeenAt,
                CanRemove: !device.Current && _serverRotatesKeys,
                NeedsPairAgain: _serverRotatesKeys && !device.Current && device.WrapKey is null))
            .OrderByDescending(device => device.IsThisDevice)
            .ThenBy(device => device.Name, StringComparer.CurrentCultureIgnoreCase)
            .ToList();
    }

    public IReadOnlyList<PairedDevice> PairedDevices()
    {
        var scope = ActiveScope;
        if (scope.Length == 0)
        {
            return [];
        }

        var thisDevice = SyncCrypto.Hex(Database.DeviceId());
        var rows = new List<PairedDevice>();
        foreach (var (deviceId, json) in Database.ListDeviceRecords(scope))
        {
            try
            {
                if (JsonNode.Parse(json) is not JsonObject item)
                {
                    throw new FormatException("A stored device record was not an object.");
                }

                var device = SyncDeviceRecord.DecodeItem(deviceId, item, new Dictionary<string, SyncFileDescriptor>());
                var name = device.Name.Length == 0 ? "Device" : device.Name;
                rows.Add(new PairedDevice(deviceId, name, device.Platform, deviceId == thisDevice));
            }
            catch (Exception ex) when (ex is FormatException or JsonException or InvalidOperationException)
            {
                Log.Write("Sync", ex);
            }
        }

        rows.Sort(static (left, right) => string.Compare(left.Name, right.Name, StringComparison.CurrentCultureIgnoreCase));
        return rows;
    }

    public string? SetWebClientAddress(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            var cleared = TryStoreWebClient(null);
            if (cleared is not null)
            {
                return cleared;
            }

            WebClientAddress = "";
            Changed?.Invoke();
            return null;
        }

        string canonical;
        try
        {
            canonical = Sealing.WebClientOrigin(trimmed);
        }
        catch (FormatException ex)
        {
            return ex.Message;
        }

        if (!string.IsNullOrWhiteSpace(Server) && Sealing.IsApiHostCoveredByClient(canonical, Server))
        {
            return Sealing.SeparateWebClientHostError;
        }

        var stored = TryStoreWebClient(canonical);
        if (stored is not null)
        {
            return stored;
        }

        WebClientAddress = canonical;
        Changed?.Invoke();
        return null;
    }

    private string? TryStoreWebClient(string? canonical)
    {
        try
        {
            if (canonical is null)
            {
                Database.DeleteSetting(KeyWebClient);
            }
            else
            {
                Database.SetSetting(KeyWebClient, canonical);
            }

            return null;
        }
        catch (SqliteException ex)
        {
            Log.Write("Settings", ex);
            return ex.Message;
        }
    }

    public void Share(ClipRecord clip, TimeSpan lifetime, bool oneView)
    {
        Lock.CheckIdleExpiry();
        if (Lock.IsLocked)
        {
            ShowHud("Unlock Yank to share clips.", undo: false);
            return;
        }

        if (_engine is null)
        {
            ShowHud("Yank is not syncing.", undo: false);
            return;
        }

        var engine = _engine;
        var webClient = string.IsNullOrWhiteSpace(WebClientAddress) ? Server : WebClientAddress;
        var lockGeneration = Lock.LockGeneration;
        _shareCts ??= new CancellationTokenSource();
        var linked = _syncCts is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(_syncCts.Token, _shareCts.Token)
            : CancellationTokenSource.CreateLinkedTokenSource(_shareCts.Token);
        var token = linked.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                var created = await engine.Share(clip, webClient, lifetime, oneView, token).ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    Lock.CheckIdleExpiry();
                    if (Lock.IsLocked || Lock.LockGeneration != lockGeneration)
                    {
                        DeleteShareQuietly(engine, created.Id);
                        return;
                    }

                    if (!CopyTextSafe(created.Link, excludeFromHistory: true))
                    {
                        DeleteShareQuietly(engine, created.Id);
                        ShowHud("Could not copy the link", undo: false);
                        return;
                    }

                    ShowHud($"Link copied · opens once, expires {DateTime.Now.Add(lifetime).ToString("d MMM", CultureInfo.CurrentCulture)}", undo: false);
                });
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception ex)
            {
                Log.Write("Share", ex);
                _queue.TryEnqueue(() => ShowHud(ex.Message, undo: false));
            }
            finally
            {
                linked.Dispose();
            }
        });
    }

    /// <summary>Takes a share back from the server when its link was never handed to the person.</summary>
    private static void DeleteShareQuietly(SyncEngine engine, byte[] id) =>
        _ = Task.Run(async () =>
        {
            try
            {
                await engine.DeleteShare(id, CancellationToken.None).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                Log.Write("Share", ex);
            }
        });

    public void CopyText(string text, bool excludeFromHistory)
    {
        Suppress();
        Native.SetClipboardText(_hook.Handle, text, excludeFromHistory);
    }

    public void PasteClip(ClipRecord clip, bool plain)
    {
        Lock.CheckIdleExpiry();
        if (Lock.IsLocked)
        {
            return;
        }

        if (!plain && clip.Kind == "image")
        {
            _ = PasteImageClipAsync(clip, Lock.LockGeneration);
            return;
        }

        try
        {
            Suppress();
            if (!plain && clip.Kind == "files")
            {
                Native.SetClipboardFiles(_hook.Handle, clip.Body.Split('\n', StringSplitOptions.RemoveEmptyEntries));
            }
            else
            {
                Native.SetClipboardText(_hook.Handle, clip.Kind == "image" ? clip.Title : clip.FullText, excludeFromHistory: false);
            }

            HidePanels();
            if (!Native.PasteKeystroke(_pasteTarget))
            {
                ShowHud("Copied. Yank could not return to that window — press Ctrl+V.", undo: false);
            }
        }
        catch (Exception ex)
        {
            Log.Write("Paste", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    public IReadOnlyList<ClipSummary> Clips() => Database.ListLiveClips();

    public void RememberForeground()
    {
        var hwnd = Native.GetForegroundWindow();
        var welcomeTryIt = WelcomePending && hwnd == Chrome.Handle(_yank.Window);
        if (hwnd == 0 || (IsOurs(hwnd) && !welcomeTryIt))
        {
            return;
        }

        _pasteTarget = hwnd;
    }

    public void OnClipboard()
    {
        if (Quitting)
        {
            return;
        }

        // Every change counts, whether another app or Yank made it, so the clipboard is emptied after the chosen time.
        ArmClipboardClear(AutoClearSeconds);
        if (Environment.TickCount64 < _suppressUntil)
        {
            return;
        }

        // The sequence number increments when the clipboard contents change, not when they are read.
        // Exclusion and the later snapshot have to be the same generation, or a password manager can
        // replace an ordinary copy in the gap and Yank would store the secret under the old permission.
        var sequence = Native.ClipboardSequence();
        bool excluded;
        try
        {
            excluded = Native.ClipboardExcluded(_hook.Handle);
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
            return;
        }

        if (Native.ClipboardSequence() != sequence || (excluded && ForgetSecrets))
        {
            return;
        }

        if (Paused)
        {
            return;
        }

        var source = "";
        try
        {
            source = Native.ForegroundExecutable();
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
        }

        if (IsExcluded(source))
        {
            return;
        }

        _ = ReadClipboard(source, sequence);
    }

    public void ColourChosen(string hex)
    {
        _picker.Hide();
        StoreText("", hex);
        PasteText(hex);
    }

    private async Task PasteImageClipAsync(ClipRecord clip, long lockGeneration)
    {
        try
        {
            if (clip.Image is null || clip.Image.Length == 0)
            {
                throw new InvalidOperationException("That image is no longer stored.");
            }

            var (width, height, bgra) = await DecodePngAsync(clip.Image);
            _queue.TryEnqueue(() =>
            {
                Lock.CheckIdleExpiry();
                if (Lock.IsLocked || Lock.LockGeneration != lockGeneration)
                {
                    return;
                }

                try
                {
                    Suppress();
                    Native.SetClipboardImage(_hook.Handle, width, height, bgra, clip.Image);
                    HidePanels();
                    if (!Native.PasteKeystroke(_pasteTarget))
                    {
                        ShowHud("Copied. Yank could not return to that window — press Ctrl+V.", undo: false);
                    }
                }
                catch (Exception ex)
                {
                    Log.Write("Paste", ex);
                    ShowHud(ex.Message, undo: false);
                }
            });
        }
        catch (Exception ex)
        {
            Log.Write("Paste", ex);
            _queue.TryEnqueue(() => ShowHud(ex.Message, undo: false));
        }
    }

    private async Task ReadClipboard(string source, uint sequence)
    {
        try
        {
            var content = Clipboard.GetContent();
            if (Native.ClipboardSequence() != sequence)
            {
                return;
            }

            if (content.Contains(StandardDataFormats.StorageItems))
            {
                var items = await content.GetStorageItemsAsync();
                var paths = new List<string>();
                foreach (var item in items)
                {
                    if (!string.IsNullOrEmpty(item.Path))
                    {
                        paths.Add(item.Path);
                    }
                }

                if (paths.Count > 0)
                {
                    var title = paths.Count == 1 ? Path.GetFileName(paths[0]) : paths.Count.ToString(CultureInfo.InvariantCulture) + " files";
                    RememberFileClip(title, string.Join('\n', paths), source, paths[0]);
                    return;
                }
            }

            if (content.Contains(StandardDataFormats.Bitmap))
            {
                await StoreBitmap(source, content);
                return;
            }

            if (content.Contains(StandardDataFormats.Text))
            {
                var text = await content.GetTextAsync();
                if (!string.IsNullOrEmpty(text))
                {
                    StoreText(source, text);
                    CleanCopiedLink(text, sequence);
                }
            }
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private async Task StoreBitmap(string source, DataPackageView content)
    {
        var reference = await content.GetBitmapAsync();
        using var stream = await reference.OpenReadAsync();
        var decoder = await BitmapDecoder.CreateAsync(stream);
        if (!FitsDecodeLimit(decoder.PixelWidth, decoder.PixelHeight))
        {
            ShowHud("That image is too large for Yank to keep.", undo: false);
            return;
        }

        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        using var output = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();
        if (output.Size > (ulong)Metrics.MaxImageBytes || output.Size > int.MaxValue)
        {
            ShowHud("That image is larger than " + (Metrics.MaxImageBytes / (1024 * 1024)).ToString(CultureInfo.InvariantCulture) + " MB, so Yank left it out.", undo: false);
            return;
        }

        var pngBytes = new byte[(int)output.Size];
        output.Seek(0);
        await output.ReadAsync(pngBytes.AsBuffer(), (uint)pngBytes.Length, InputStreamOptions.None);
        RememberImageClip(source, pngBytes);
    }

    private static bool FitsDecodeLimit(long width, long height)
    {
        if (width <= 0 || height <= 0)
        {
            return false;
        }

        var maxPixels = Metrics.MaxDecodedImageBytes / BgraBytesPerPixel;
        if (width > maxPixels || height > maxPixels)
        {
            return false;
        }

        return width * height <= maxPixels;
    }

    private static async Task<(int Width, int Height, byte[] Bgra)> DecodePngAsync(byte[] pngBytes)
    {
        using var stream = new InMemoryRandomAccessStream();
        await stream.WriteAsync(pngBytes.AsBuffer());
        stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(stream);
        if (!FitsDecodeLimit(decoder.PixelWidth, decoder.PixelHeight))
        {
            throw new InvalidOperationException("That image is too large to paste.");
        }

        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        if (!FitsDecodeLimit(bitmap.PixelWidth, bitmap.PixelHeight))
        {
            throw new InvalidOperationException("The stored image has invalid dimensions.");
        }

        var byteCount = (long)bitmap.PixelWidth * bitmap.PixelHeight * BgraBytesPerPixel;

        var buffer = new global::Windows.Storage.Streams.Buffer((uint)byteCount);
        bitmap.CopyToBuffer(buffer);
        var reader = DataReader.FromBuffer(buffer);
        var pixels = new byte[(int)byteCount];
        reader.ReadBytes(pixels);
        return (bitmap.PixelWidth, bitmap.PixelHeight, pixels);
    }

    private void StoreText(string source, string text)
    {
        var trimmed = text.Trim();
        var link = TextCapturePlan.IsLink(trimmed);
        var body = link ? trimmed : text;
        var title = TextCapturePlan.FirstLine(body, Metrics.TitleLimit);
        var kind = link ? "link" : "text";
        var now = NowMillis();
        var deviceOrigin = SyncCrypto.Hex(Database.DeviceId());

        // Deduplicate against live clips only so deleted tombstones never reappear under their old IDs.
        var existing = Database.FindLiveTextClip(kind, body);
        if (existing is null)
        {
            existing = new ClipRecord
            {
                Id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize)),
                Kind = kind,
                Title = title.Length == 0 ? "Clip" : title,
                Body = "",
                Created = now,
                Changed = now,
                DeviceOrigin = deviceOrigin,
                DeviceName = DeviceNames.Normalize(null),
            };
            TextCapturePlan.Apply(existing, body);
        }
        else
        {
            existing.Title = title.Length == 0 ? "Clip" : title;
            existing.Created = now;
            existing.Changed = now;
            existing.DeviceOrigin = deviceOrigin;
            existing.DeviceName = DeviceNames.Normalize(null);
        }

        existing.SourceApp = source;
        Database.SaveLocalClip(existing, ActiveScope);
        Database.TrimHistory(Metrics.HistoryLimitMax, ActiveScope);
        _tray.Dip();
        AfterLocalChange();
    }

    private void RememberImageClip(string source, byte[] pngBytes)
    {
        var now = NowMillis();
        var deviceOrigin = SyncCrypto.Hex(Database.DeviceId());
        var existing = Database.FindLiveImageClip(pngBytes);
        if (existing is null)
        {
            existing = new ClipRecord
            {
                Id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize)),
                Kind = "image",
                Title = "Image",
                Body = "",
                Created = now,
                Changed = now,
                Image = pngBytes,
                DeviceOrigin = deviceOrigin,
                DeviceName = DeviceNames.Normalize(null),
            };
        }
        else
        {
            existing.Created = now;
            existing.Changed = now;
            existing.DeviceOrigin = deviceOrigin;
            existing.DeviceName = DeviceNames.Normalize(null);
        }

        existing.SourceApp = source;
        Database.SaveLocalClip(existing, ActiveScope);
        Database.TrimHistory(Metrics.HistoryLimitMax, ActiveScope);
        _tray.Dip();
        AfterLocalChange();
    }

    private void RememberFileClip(string title, string body, string source, string filePath)
    {
        var now = NowMillis();
        var existing = Database.FindLiveFileClip(body);
        if (existing is null)
        {
            existing = new ClipRecord
            {
                Id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize)),
                Kind = "files",
                Title = title,
                Body = body,
                Created = now,
                Changed = now,
                FilePath = filePath,
            };
        }
        else
        {
            existing.Title = title;
            existing.FilePath = filePath;
            existing.Created = now;
            existing.Changed = now;
        }

        existing.SourceApp = source;
        Database.SaveLocalClip(existing, ActiveScope);
        Database.TrimHistory(Metrics.HistoryLimitMax, ActiveScope);
        _tray.Dip();
        AfterLocalChange();
    }

    private void PasteText(string text)
    {
        try
        {
            Suppress();
            Native.SetClipboardText(_hook.Handle, text, excludeFromHistory: false);
            HidePanels();
            if (!Native.PasteKeystroke(_pasteTarget))
            {
                ShowHud("Copied. Yank could not return to that window — press Ctrl+V.", undo: false);
            }
        }
        catch (Exception ex)
        {
            Log.Write("Paste", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void GrabText()
    {
        HidePanels();
        _ = GrabAsync();
    }

    private async Task GrabAsync()
    {
        try
        {
            if (await PickAreaAsync() is not { } area)
            {
                return;
            }

            var text = await ScreenText.Read(area.Bgra, area.Width, area.Height);
            if (text.Trim().Length == 0)
            {
                ShowHud("No text was found.", undo: false);
                return;
            }

            StoreText("", text);
            PasteText(text);
        }
        catch (Exception ex)
        {
            Log.Write("Grab", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void ReadQrCode()
    {
        HidePanels();
        _ = ReadQrCodeAsync();
    }

    private async Task ReadQrCodeAsync()
    {
        try
        {
            if (await PickAreaAsync() is not { } area)
            {
                return;
            }

            var code = await Task.Run(() => QrCodeReader.Read(area.Bgra, area.Width, area.Height));
            if (code is null)
            {
                ShowHud("No QR code found.", undo: false);
                return;
            }

            StoreText("", code);
            CopyText(code, false);
            ShowHud("Code copied", undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("QrCode", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void CaptureArea()
    {
        HidePanels();
        _ = CaptureAreaAsync();
    }

    private async Task CaptureAreaAsync()
    {
        try
        {
            if (await PickAreaAsync() is not { } area)
            {
                return;
            }

            var png = await ScreenCapture.EncodePngAsync(area.Bgra, area.Width, area.Height);
            if (png.Length > Metrics.MaxImageBytes)
            {
                ShowHud("That capture is larger than " + (Metrics.MaxImageBytes / (1024 * 1024)).ToString(CultureInfo.InvariantCulture) + " MB, so Yank left it out.", undo: false);
                return;
            }

            RememberImageClip("", png);
            ShowHud("Saved to your clips", undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("Capture", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    /// <summary>Lets the panels finish hiding, then asks the person to drag over part of the screen.</summary>
    private static async Task<CapturedArea?> PickAreaAsync()
    {
        await Task.Delay(PanelHideSettleMilliseconds);
        return await AreaPicker.Pick();
    }

    private void PickColour()
    {
        RememberForeground();
        HidePanels();
        _picker.Show();
    }

    private void TranslateText(string text)
    {
        HidePanels();
        _ = TranslateAsync(text);
    }

    private async Task TranslateAsync(string text)
    {
        try
        {
            if (text.Length == 0)
            {
                var content = Clipboard.GetContent();
                if (content.Contains(StandardDataFormats.Text))
                {
                    text = await content.GetTextAsync();
                }
            }

            Open("https://www.bing.com/translator?text=" + Uri.EscapeDataString(text));
        }
        catch (Exception ex)
        {
            Log.Write("Translate", ex);
            _queue.TryEnqueue(() => ShowHud(ex.Message, undo: false));
        }
    }

    private async Task CreateAccountAsync(InviteLink? invite, SyncProvider provider)
    {
        if (SyncBusy)
        {
            return;
        }

        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        SyncClient? client = null;
        AccountKeys? keys = null;
        string? webClient = null;
        try
        {
            if (invite is null)
            {
                invite = await _privateSync.DiscoverCloudflareInviteAsync(CancellationToken.None).ConfigureAwait(false);
            }
            else
            {
                await _privateSync.PrepareAsync(invite.ServerAddress, provider, CancellationToken.None).ConfigureAwait(false);
            }

            var server = invite.ServerAddress;
            var token = invite.Token;
            webClient = invite.WebClientAddress;
            if (invite.Headers.Count > 0)
            {
                _grants.SaveHeaders(invite.ServerAddress, invite.Headers);
            }

            var createdKeys = ReservePendingSeed(server);
            keys = createdKeys;
            client = OpenAccountClient(server, createdKeys);
            client.AccountAccepted = origin => PersistAcceptedSeed(origin, createdKeys);
            await client.Info(CancellationToken.None).ConfigureAwait(false);
            await client.CreateAccount(token, CancellationToken.None).ConfigureAwait(false);
            PersistAcceptedSeed(client.Origin, createdKeys);
            await SyncEngine.WriteAccountMarkerAsync(client, CancellationToken.None).ConfigureAwait(false);
            var engine = new SyncEngine(Database, client, client.DeviceName, onError: Log.Write);
            var state = Database.GetSyncAccountState(engine.Scope);
            Database.SaveSyncAccountState(engine.Scope, state with { MarkerReady = true });
            await engine.RegisterInboxKeyAsync(CancellationToken.None).ConfigureAwait(false);
            await engine.RegisterDeviceAsync(null, CancellationToken.None).ConfigureAwait(false);
            await EstablishRecoveryAsync(client, engine, createdKeys, CancellationToken.None).ConfigureAwait(false);
            var origin = client.Origin;
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = "";
                SaveAccount(origin, createdKeys, seen: false);
                if (webClient is not null && SetWebClientAddress(webClient) is { } webError)
                {
                    Log.Write("Sync", new InvalidOperationException(webError));
                }

                SyncNow();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
            if (client?.ServerAcceptedAccount == true && keys is not null)
            {
                var origin = client.Origin;
                var kept = keys;
                PersistAcceptedSeed(origin, kept);
                _queue.TryEnqueue(() =>
                {
                    SyncBusy = false;
                    SyncError = ex.Message;
                    SaveAccount(origin, kept, seen: false);
                });
            }
            else
            {
                _queue.TryEnqueue(() =>
                {
                    SyncBusy = false;
                    SyncError = ex.Message;
                    Changed?.Invoke();
                });
            }
        }
        finally
        {
            if (client is not null && keys is not null && !client.ServerAcceptedAccount)
            {
                AbandonAttempt(client.Origin, keys);
            }

            client?.Dispose();
        }
    }

    private async Task JoinAsync(PairingLink link, SyncProvider provider)
    {
        if (SyncBusy)
        {
            return;
        }

        var server = link.ServerAddress;
        var code = link.Code;

        CancelPairing();
        SyncBusy = true;
        SyncError = "";
        Changed?.Invoke();
        var cts = new CancellationTokenSource(TimeSpan.FromMinutes(PairingMinutes));
        _pairing = cts;
        var token = cts.Token;

        SyncClient? relayClient = null;
        SyncClient? accountClient = null;
        AccountKeys? joinedAccount = null;
        byte[]? secret = null;
        byte[]? mlkemSeed = null;
        var joined = false;
        try
        {
            var canonicalServer = ServerAddress.Canonical(server);
            var parsed = Pairing.ReadCode(code);
            await _privateSync.PrepareAsync(canonicalServer, provider, token).ConfigureAwait(false);
            if (Pairing.IsPairingTwo(parsed.Capability))
            {
                await JoinTwoAsync(canonicalServer, code, parsed, token).ConfigureAwait(false);
                return;
            }

            var keys = Pairing.KeysFor(parsed.Commitment);
            var now = NowSeconds();
            var expiresAt = now + SyncCrypto.PairingWindowSeconds;
            if (!Database.TryConsumePairing("join", SyncCrypto.Hex(keys.Id), expiresAt, now))
            {
                throw new InvalidOperationException("That pairing code has already been used.");
            }

            secret = SyncCrypto.Random(SyncCrypto.X25519Size);
            var publicKey = SyncCrypto.X25519Public(secret);
            mlkemSeed = Pairing.IsHybrid(parsed.Capability) && PostQuantum.MlKemWorks
                ? PostQuantum.GenerateMlKemSeed()
                : [];
            var mlkemPublic = mlkemSeed.Length == 0 ? [] : PostQuantum.MlKemPublic(mlkemSeed);
            var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
            var request = Pairing.SealRequest(keys, canonicalServer, publicKey, nonce, mlkemPublic);
            var requestHash = SyncCrypto.Sha256(request);
            var confirmation = Pairing.Confirmation(keys, canonicalServer, publicKey, mlkemPublic);

            relayClient = OpenPairingClient(canonicalServer);
            await relayClient.PostPairing("request", SyncCrypto.Hex(keys.Id), request, token).ConfigureAwait(false);

            _queue.TryEnqueue(() =>
            {
                if (!token.IsCancellationRequested)
                {
                    SyncBusy = false;
                    JoinConfirmation = confirmation;
                    JoinExpiresAt = expiresAt;
                    Changed?.Invoke();
                }
            });

            while (NowSeconds() < expiresAt && !token.IsCancellationRequested)
            {
                var messages = await relayClient.FetchPairing(SyncCrypto.Hex(keys.Id), "response", token).ConfigureAwait(false);
                if (messages.Count > 1)
                {
                    throw new InvalidOperationException("More than one pairing response arrived for this code.");
                }

                if (messages.Count == 1)
                {
                    var account = Pairing.OpenResponse(code, canonicalServer, secret, publicKey, request, messages[0], NowSeconds(), mlkemSeed);
                    joinedAccount = account;
                    accountClient = OpenAccountClient(canonicalServer, account);
                    await accountClient.SignIn(token).ConfigureAwait(false);
                    await SyncEngine.VerifyAccountMarkerAsync(accountClient, token).ConfigureAwait(false);
                    var engine = new SyncEngine(Database, accountClient, accountClient.DeviceName, onError: Log.Write);
                    await engine.RegisterDeviceAsync(requestHash, token).ConfigureAwait(false);
                    var origin = accountClient.Origin;
                    joined = true;
                    _queue.TryEnqueue(() =>
                    {
                        SyncBusy = false;
                        SyncError = "";
                        JoinConfirmation = "";
                        JoinExpiresAt = 0;
                        SaveAccount(origin, account, seen: true);
                        SyncNow();
                        ShowHud("Device added", undo: false);
                    });
                    return;
                }

                await Task.Delay(Metrics.PairingPollMilliseconds, token).ConfigureAwait(false);
            }

            if (!token.IsCancellationRequested)
            {
                _queue.TryEnqueue(() =>
                {
                    CancelPairing();
                    SyncError = "No device answered the pairing code.";
                    Changed?.Invoke();
                });
            }
        }
        catch (OperationCanceledException)
        {
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                Changed?.Invoke();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            _queue.TryEnqueue(() =>
            {
                CancelPairing();
                SyncError = ex.Message;
                Changed?.Invoke();
            });
        }
        finally
        {
            if (secret is not null)
            {
                CryptographicOperations.ZeroMemory(secret);
            }

            if (mlkemSeed is not null)
            {
                CryptographicOperations.ZeroMemory(mlkemSeed);
            }

            if (!joined && accountClient is not null && joinedAccount is not null)
            {
                AbandonAttempt(accountClient.Origin, joinedAccount);
            }

            relayClient?.Dispose();
            accountClient?.Dispose();
        }
    }

    private async Task PollOffer(PairingOffer offer, CancellationToken token)
    {
        SyncClient? client = null;
        try
        {
            var keys = Pairing.KeysFor(offer.Commitment);
            client = OpenPairingClient(offer.ServerAddress);
            while (!token.IsCancellationRequested && NowSeconds() < offer.ExpiresAt)
            {
                var messages = await client.FetchPairing(SyncCrypto.Hex(keys.Id), "request", token).ConfigureAwait(false);
                if (Pairing.HasAuthenticatedRequest(messages, offer))
                {
                    _queue.TryEnqueue(() =>
                    {
                        if (!token.IsCancellationRequested && ReferenceEquals(_offer, offer) && !OfferWaitingForDevice && !OfferAwaitingConfirmation)
                        {
                            OfferAwaitingConfirmation = true;
                            OfferStatus = "Enter the confirmation code shown on the other device.";
                            Changed?.Invoke();
                        }
                    });
                    return;
                }

                await Task.Delay(Metrics.PairingPollMilliseconds, token).ConfigureAwait(false);
            }

            if (!token.IsCancellationRequested)
            {
                _queue.TryEnqueue(() =>
                {
                    if (ReferenceEquals(_offer, offer) && !OfferWaitingForDevice)
                    {
                        OfferStatus = "Expired";
                        OfferAwaitingConfirmation = false;
                        Changed?.Invoke();
                    }
                });
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            _queue.TryEnqueue(() =>
            {
                SyncError = ex.Message;
                Changed?.Invoke();
            });
        }
        finally
        {
            client?.Dispose();
        }
    }

    private async Task SendOfferAsync(PairingOffer offer, string confirmation, CancellationToken token)
    {
        if (_keys is null)
        {
            return;
        }

        var activeKeys = _keys;
        SyncClient? client = null;
        try
        {
            client = OpenAccountClient(offer.ServerAddress, activeKeys);
            var keys = Pairing.KeysFor(offer.Commitment);
            var messages = await client.FetchPairing(SyncCrypto.Hex(keys.Id), "request", token).ConfigureAwait(false);
            var approval = Pairing.ApproveRequest(messages, confirmation, offer, NowSeconds());

            var now = NowSeconds();
            if (now >= offer.ExpiresAt)
            {
                throw new InvalidOperationException("That pairing code has expired.");
            }

            if (!Database.TryConsumePairing("offer", SyncCrypto.Hex(keys.Id), offer.ExpiresAt, now))
            {
                throw new InvalidOperationException("That pairing code has already been used.");
            }

            var ephemeral = SyncCrypto.Random(SyncCrypto.X25519Size);
            var sealedSeed = Pairing.SealSeed(activeKeys.Chain, offer, keys, approval.RecipientPublicKey, approval.MlKemPublicKey, approval.RequestMessage, ephemeral);
            var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
            var response = Pairing.SealResponse(offer, keys, approval.RecipientPublicKey, approval.RequestMessage, sealedSeed, nonce);

            if (NowSeconds() >= offer.ExpiresAt)
            {
                throw new InvalidOperationException("That pairing code has expired.");
            }

            await client.PostPairing("response", SyncCrypto.Hex(keys.Id), response, token).ConfigureAwait(false);
            await AwaitPairedDeviceAsync(client, offer, approval.RequestHash, token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                Changed?.Invoke();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Pairing", ex);
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = ex.Message;
                Changed?.Invoke();
            });
        }
        finally
        {
            client?.Dispose();
        }
    }

    /// <summary>After the key chain was sent: waits until the new device has registered itself, and tells the person.</summary>
    private async Task AwaitPairedDeviceAsync(SyncClient client, PairingOffer offer, byte[] requestHash, CancellationToken token)
    {
        _queue.TryEnqueue(() =>
        {
            if (ReferenceEquals(_offer, offer))
            {
                SyncBusy = false;
                OfferAwaitingConfirmation = false;
                OfferWaitingForDevice = true;
                OfferStatus = "Waiting for the new device to join…";
                Changed?.Invoke();
            }
        });

        var engine = new SyncEngine(Database, client, client.DeviceName, onError: Log.Write);
        while (NowSeconds() < offer.ExpiresAt && !token.IsCancellationRequested)
        {
            var pairedDeviceId = await engine.FindPairedDeviceAsync(requestHash, token).ConfigureAwait(false);
            if (pairedDeviceId is not null)
            {
                _queue.TryEnqueue(() =>
                {
                    CancelPairing();
                    ShowHud("Device added", undo: false);
                });
                return;
            }

            await Task.Delay(Metrics.PairingPollMilliseconds, token).ConfigureAwait(false);
        }

        if (!token.IsCancellationRequested)
        {
            _queue.TryEnqueue(() =>
            {
                CancelPairing();
                SyncError = "The other device did not finish joining in time.";
                Changed?.Invoke();
            });
        }
    }

    private SyncClient OpenAccountClient(string server, AccountKeys keys) =>
        new(server, keys, deviceKeys: _deviceKeys, grants: _grants, requestHeaders: _grants.LoadHeaders,
            transport: _privateSync.ForServer(server));

    private SyncClient OpenPairingClient(string server) =>
        new(server, AccountKeys.CreateNew(), requestHeaders: _grants.LoadHeaders, transport: _privateSync.ForServer(server));

    // The server already has this account, so a later sign-in failure must not drop the seed.
    private void PersistAcceptedSeed(string server, AccountKeys keys)
    {
        Database.SetSetting(KeyServer, ServerAddress.Canonical(server));
        Database.SetSetting(KeyProtected, Secrets.Protect(keys.Chain));
        Database.SetSetting(KeyRecoverySeen, "0");
        ClearPendingSeed();
    }

    private AccountKeys ReservePendingSeed(string server)
    {
        var origin = ServerAddress.Canonical(server);
        lock (_pendingSeedGate)
        {
            var pendingServer = Database.GetSetting(KeyPendingServer);
            var pendingSeed = Database.GetSetting(KeyPendingProtected);
            var hasPending = !string.IsNullOrEmpty(pendingServer) && !string.IsNullOrEmpty(pendingSeed);
            if (hasPending && !string.Equals(ServerAddress.Canonical(pendingServer!), origin, StringComparison.Ordinal))
            {
                throw new InvalidOperationException("An account creation is already pending for another server. Disconnect first.");
            }

            if (hasPending)
            {
                return UnprotectAccountSeed(pendingSeed!);
            }

            var created = AccountKeys.CreateNew();
            Database.SetSetting(KeyPendingServer, origin);
            Database.SetSetting(KeyPendingProtected, Secrets.Protect(created.Chain));
            var storedServer = Database.GetSetting(KeyPendingServer);
            var storedSeed = Database.GetSetting(KeyPendingProtected);
            if (!string.Equals(storedServer, origin, StringComparison.Ordinal) || string.IsNullOrEmpty(storedSeed))
            {
                throw new InvalidOperationException("Could not save the account key before creating it.");
            }

            return UnprotectAccountSeed(storedSeed);
        }
    }

    private void ClearPendingSeed()
    {
        lock (_pendingSeedGate)
        {
            Database.DeleteSetting(KeyPendingServer);
            Database.DeleteSetting(KeyPendingProtected);
        }
    }

    private static AccountKeys UnprotectAccountSeed(string protectedSeed)
    {
        var plain = Secrets.Unprotect(protectedSeed);
        try
        {
            return AccountKeys.FromChain(plain);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    private void AbandonAttempt(string server, AccountKeys keys)
    {
        try
        {
            var origin = ServerAddress.Canonical(server);
            var activeServer = Server;
            var activeAccount = _keys?.AccountId;
            var sameServer = activeServer.Length > 0 && string.Equals(activeServer, origin, StringComparison.Ordinal);
            var sameAccount = activeAccount is not null && activeAccount.AsSpan().SequenceEqual(keys.AccountId);
            if (!(sameServer && sameAccount))
            {
                _grants.Delete(origin, keys.AccountId);
            }

            if (!sameServer)
            {
                _deviceKeys.Delete(origin);
            }
        }
        catch (Exception ex) when (ex is CryptographicException or FormatException)
        {
            Log.Write("Sync", ex);
        }
    }

    private void SaveAccount(string server, AccountKeys keys, bool seen)
    {
        _serverEndedAccount = false;
        var nextServer = ServerAddress.Canonical(server);
        var previousServer = Server;
        var previousAccount = _keys?.AccountId;
        var serverChanged = previousServer.Length > 0 && !string.Equals(previousServer, nextServer, StringComparison.Ordinal);
        var accountChanged = previousAccount is not null && !previousAccount.AsSpan().SequenceEqual(keys.AccountId);
        if ((serverChanged || accountChanged) && previousAccount is not null && previousServer.Length > 0)
        {
            try
            {
                _grants.Delete(previousServer, previousAccount);
                if (serverChanged)
                {
                    _deviceKeys.Delete(previousServer);
                }
            }
            catch (Exception ex) when (ex is CryptographicException or FormatException)
            {
                Log.Write("Sync", ex);
            }
        }

        var oldScope = ActiveScope;
        var newScope = YankDatabase.AccountScope(server, keys.AccountId);
        CancelActiveSync();
        if (oldScope.Length > 0 && !string.Equals(oldScope, newScope, StringComparison.Ordinal))
        {
            Database.ClearPendingForScope(oldScope);
        }

        _keys = keys;
        Server = nextServer;
        Database.SetSetting(KeyServer, Server);
        Database.SetSetting(KeyProtected, Secrets.Protect(keys.Chain));
        Database.DeleteSetting(KeyRetired);
        Database.SetSetting(KeyRecoverySeen, seen ? "1" : "0");
        ClearPendingSeed();
        Connect();
        Changed?.Invoke();
    }

    private void LoadAccount()
    {
        var seed = Database.GetSetting(KeyProtected);
        var savedWebClient = Database.GetSetting(KeyWebClient);
        if (!string.IsNullOrWhiteSpace(savedWebClient))
        {
            try
            {
                WebClientAddress = Sealing.WebClientOrigin(savedWebClient);
            }
            catch (FormatException ex)
            {
                Log.Write("Sync", new InvalidOperationException("The saved web client address was set aside: " + ex.Message, ex));
                WebClientAddress = "";
            }
        }

        var server = Database.GetSetting(KeyServer);
        if (string.IsNullOrEmpty(seed) || string.IsNullOrEmpty(server))
        {
            return;
        }

        try
        {
            var plain = Secrets.Unprotect(seed);
            try
            {
                _keys = AccountKeys.FromChain(plain);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
            }

            Server = ServerAddress.Canonical(server);
            if (Database.GetSetting(KeyRetired) == "1")
            {
                _serverEndedAccount = true;
                SyncNeedsAttention = true;
                return;
            }

            Connect();
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
            SyncNeedsAttention = true;
        }
    }

    private void Connect()
    {
        if (_keys is null || Server.Length == 0)
        {
            return;
        }

        CancelActiveSync();
        _client?.Dispose();
        _client = OpenAccountClient(Server, _keys);
        _engine = new SyncEngine(Database, _client, _client.DeviceName, onError: Log.Write);
        _syncCts = new CancellationTokenSource();
        UpdateLan();
    }

    private void CancelActiveSync()
    {
        _accountGeneration++;
        _syncing = false;
        _syncCts?.Cancel();
        _syncCts?.Dispose();
        _syncCts = null;
        StopLan();
    }

    // The choice may also arrive from another device in a sync pass.
    private void LoadRetention()
    {
        if (int.TryParse(Database.GetSetting(KeyRetention), out var retention) && RetentionChoices.Contains(retention))
        {
            RetentionDays = retention;
        }
    }

    private void LoadSettings()
    {
        Paused = Database.GetSetting(KeyPaused) == "1";
        StartWithWindows = Database.GetSetting(KeyStartup) == "1";
        ForgetSecrets = Database.GetSetting(KeyForgetSecrets) != "0";
        LoadAwakeSettings();
        LoadAgentSettings();
        ShowInTray = Database.GetSetting(KeyShowInTray) != "0";
        LoadRetention();

        var savedKey = Database.GetSetting(KeyPanel);
        if (Database.GetSetting(KeyPanelMigrated) != "1")
        {
            Database.SetSetting(KeyPanelMigrated, "1");
            if (string.Equals(savedKey, LegacyLauncherKey, StringComparison.OrdinalIgnoreCase))
            {
                savedKey = HotkeyGesture.PanelDefault.Text;
                Database.SetSetting(KeyPanel, savedKey);
            }
        }

        PanelKey = ParseGesture(savedKey, HotkeyGesture.PanelDefault);
        MigrateAliases();
        MigratePinned();
        var lockEnabled = Database.GetSetting(KeyAppLockEnabled) == "1";
        var lockTimeout = AppLockTimeoutMeta.Parse(Database.GetSetting(KeyAppLockTimeout));
        Lock.Configure(lockEnabled, lockTimeout);
    }

    // A pinned text clip becomes a Saved text item with the clip's own id, so a device that migrates later reaches the same record.
    // Pinned images and files, and text too long to paste, stay pinned.
    private void MigratePinned()
    {
        var clips = new List<ClipRecord>();
        var items = new List<SnippetRecord>();
        var now = NowMillis();
        foreach (var summary in Database.ListLiveClips().Where(clip => clip.Pinned && clip.Kind is "text" or "link"))
        {
            var clip = Database.FindClip(summary.Id);
            if (clip is null || clip.Deleted || !clip.Pinned || clip.HasTextFile)
            {
                continue;
            }

            var text = clip.FullText;
            if (string.IsNullOrWhiteSpace(text) || Encoding.UTF8.GetByteCount(text) > MaxMigratedBytes)
            {
                continue;
            }

            if (Database.FindSnippet(clip.Id) is null)
            {
                var stamp = Math.Max(clip.PinnedAt, Math.Max(clip.BookmarkedAt, clip.TagsAt));
                stamp = stamp > 0 ? stamp : clip.Changed;
                items.Add(new SnippetRecord
                {
                    Id = clip.Id,
                    Kind = SavedKind.Text,
                    CreatedAt = clip.Created,
                    Name = SavedNameOf(clip, text),
                    NameChangedAt = stamp,
                    Body = text,
                    TextChangedAt = stamp,
                    KeywordChangedAt = stamp,
                    Group = FirstTag(clip.TagsJson),
                    GroupChangedAt = stamp,
                    DeletedChangedAt = stamp,
                });
            }

            clip.Pinned = false;
            clip.PinnedAt = now;
            clip.Bookmarked = false;
            clip.BookmarkedAt = now;
            clip.TagsJson = "[]";
            clip.TagsAt = now;
            clips.Add(clip);
        }

        if (clips.Count == 0)
        {
            return;
        }

        Database.SaveLocalBatch(clips, items, ActiveScope);
        ScheduleSync();
    }

    private static string SavedNameOf(ClipRecord clip, string text)
    {
        var title = clip.AiTitle?.Trim() ?? "";
        var name = title.Length > 0 ? title : TextCapturePlan.FirstLine(text, MaxMigratedNameLength);
        return name.Length > MaxMigratedNameLength ? name[..(MaxMigratedNameLength - 1)] + "…" : name;
    }

    private static string FirstTag(string tagsJson)
    {
        try
        {
            return JsonNode.Parse(tagsJson) is JsonArray tags && tags.Count > 0 ? tags[0]?.GetValue<string>()?.Trim() ?? "" : "";
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or FormatException)
        {
            return "";
        }
    }

    // Saved keywords replace per-item aliases: an alias for a Saved item becomes its keyword once.
    private void MigrateAliases()
    {
        if (Database.GetSetting(KeyAliasesMigrated) == "1")
        {
            return;
        }

        foreach (var (key, value) in Database.ListSettings())
        {
            if (!key.StartsWith(AliasPrefix, StringComparison.Ordinal) || !value.StartsWith(SnippetIdPrefix, StringComparison.Ordinal))
            {
                continue;
            }

            var alias = key[AliasPrefix.Length..].TrimStart(';');
            var snippet = Database.FindSnippet(value[SnippetIdPrefix.Length..]);
            if (snippet is null || snippet.Deleted || snippet.Keyword.Length > 0 || alias.Length == 0 || alias.Any(char.IsWhiteSpace))
            {
                continue;
            }

            if (Database.ListSnippets().Any(item => string.Equals(item.Keyword, alias, StringComparison.OrdinalIgnoreCase)))
            {
                continue;
            }

            var now = NowMillis();
            snippet.Keyword = alias;
            snippet.KeywordChangedAt = now;
            Database.SaveLocalSnippet(snippet, ActiveScope);
            Database.DeleteSetting(key);
        }

        Database.SetSetting(KeyAliasesMigrated, "1");
    }

    private void RegisterSavedHotkeys()
    {
        PanelRegistered = TryRegister(HotkeyPanel, PanelKey);
        if (!PanelRegistered)
        {
            Log.Write("Hotkey", new InvalidOperationException(PanelKey.Text + " is already in use."));
        }

        if (!TryRegister(HotkeySettings, HotkeyGesture.SettingsDefault))
        {
            Log.Write("Hotkey", new InvalidOperationException("Ctrl+, is already in use."));
        }

        if (!TryRegister(HotkeyPastePlain, HotkeyGesture.PastePlainDefault))
        {
            Log.Write("Hotkey", new InvalidOperationException(HotkeyGesture.PastePlainDefault.Text + " is already in use."));
        }

        if (!TryRegister(HotkeySaveToLibrary, HotkeyGesture.SaveDefault))
        {
            Log.Write("Hotkey", new InvalidOperationException(HotkeyGesture.SaveDefault.Text + " is already in use."));
        }

        for (var index = 0; index < CommandCatalog.GlobalKeyed.Count; index++)
        {
            var gesture = HotkeyGesture.Parse(CommandCatalog.GlobalKeyed[index].Shortcut);
            if (!TryRegister(HotkeyCommandBase + index, gesture))
            {
                Log.Write("Hotkey", new InvalidOperationException(gesture.Text + " is already in use."));
            }
        }
    }

    private bool TryRegister(int id, HotkeyGesture gesture)
    {
        Native.UnregisterHotKey(_hook.Handle, id);
        if (Native.RegisterHotKey(_hook.Handle, id, gesture.Modifiers | Native.ModNoRepeat, gesture.Key))
        {
            return true;
        }

        var error = Marshal.GetLastWin32Error();
        if (error != HotkeyTaken)
        {
            Log.Write("Hotkey", new InvalidOperationException(gesture.Text + " was not registered (" + error + ")."));
        }

        return false;
    }

    private void ArmUndo(string label, UndoScope scope, Action undo)
    {
        _undo = undo;
        _undoScope = scope;
        _hud.Show(label, Undo);
    }

    private void AfterLocalChange()
    {
        ForgetDigest();
        ScheduleSync();
        RefreshOpen();
        RefreshJumpList();
        Changed?.Invoke();
    }

    private void RefreshJumpList() => _notifier.UpdateJumpList(Lock.IsEnabled ? [] : Clips(), Paused);

    private void ScheduleSync()
    {
        if (_engine is null)
        {
            return;
        }

        _debounce.Stop();
        _debounce.Start();
    }

    private void RefreshOpen()
    {
        if (_panel.IsOpen)
        {
            _panel.Refresh();
        }
    }

    private void Index()
    {
        IReadOnlyList<IndexedApp> apps;
        IReadOnlyList<IndexedFile> files;
        try
        {
            apps = StartMenu.Read();
        }
        catch (Exception ex)
        {
            Log.Write("Apps", ex);
            apps = [];
        }

        try
        {
            files = FileIndex.Read();
        }
        catch (Exception ex)
        {
            Log.Write("Files", ex);
            files = [];
        }

        _queue.TryEnqueue(() =>
        {
            _apps = apps;
            _files = files;
            RefreshOpen();
        });
    }

    private void ApplyTheme()
    {
        Motion.Refresh();
        var color = _ui.GetColorValue(UIColorType.Background);
        Theme.Apply(color.R + color.G + color.B < Metrics.DarkChannelSum);
        Changed?.Invoke();
    }

    private Library Snapshot()
    {
        var usage = new Dictionary<string, UsageRecord>();
        foreach (var row in Database.AllUsage())
        {
            usage[row.Key] = row;
        }

        var items = SavedSnapshot();
        return new Library
        {
            Clips = Lock.IsLocked ? [] : Database.ListLiveClips(),
            Snippets = Lock.IsLocked ? [] : Database.ListSnippets(),
            Items = items,
            PageMinutes = PageMinutes(items),
            Apps = _apps,
            Files = _files,
            Usage = usage,
            DeviceNames = DeviceNamesById(),
            LocalDevice = SyncCrypto.Hex(Database.DeviceId()),
            AskAgent = AskAgentTitle,
            AgentSessions = _agentSessions,
            Digest = Lock.IsLocked ? null : DigestForPanel(),
            MeetingRunning = MeetingRunning,
            VoiceMemoRunning = _voiceRecorder is not null,
        };
    }

    // Rebuilt after each sync pass and whenever the account changes, not on every keystroke.
    private Dictionary<string, string> DeviceNamesById()
    {
        var scope = ActiveScope;
        if (_deviceNames is null || _deviceNamesScope != scope)
        {
            _deviceNames = PairedDevices().ToDictionary(device => device.Id, device => device.Name, StringComparer.Ordinal);
            _deviceNamesScope = scope;
        }

        return _deviceNames;
    }

    private bool IsExcluded(string source)
    {
        if (source.Length == 0)
        {
            return false;
        }

        var name = Path.GetFileName(source);
        foreach (var excluded in Database.ExcludedApps())
        {
            if (excluded.Equals(name, StringComparison.OrdinalIgnoreCase) || excluded.Equals(source, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    private bool IsOurs(nint hwnd) => hwnd == Chrome.Handle(_anchor) || hwnd == Chrome.Handle(_panel.Window) || hwnd == Chrome.Handle(_menu.Window) || hwnd == Chrome.Handle(_yank.Window) || hwnd == Chrome.Handle(_picker.Window);

    private void Suppress() => _suppressUntil = Environment.TickCount64 + Metrics.ClipboardSuppressMilliseconds;

    private static bool CanShare(ClipRecord clip) =>
        !clip.Deleted && (clip.Kind is "text" or "link" || (clip.Kind == "image" && clip.Image is { Length: > 0 }));

    private static HotkeyGesture ParseGesture(string? text, HotkeyGesture fallback)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return fallback;
        }

        try
        {
            return HotkeyGesture.Parse(text);
        }
        catch (Exception ex)
        {
            Log.Write("Hotkey", ex);
            return fallback;
        }
    }

    private static void Open(string path) => Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });

    private static void Reveal(string path) => Process.Start(new ProcessStartInfo("explorer.exe", "/select,\"" + path + "\"") { UseShellExecute = true });

    private static string FirstPath(ClipRecord clip) => clip.FilePath.Length > 0 ? clip.FilePath : clip.Body.Split('\n', 2)[0];

    private static long NowMillis() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    private static long NowSeconds() => DateTimeOffset.UtcNow.ToUnixTimeSeconds();
}
