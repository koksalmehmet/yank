// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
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

internal sealed class Host
{
    private const int HotkeyLauncher = 1;
    private const int HotkeyClipboard = 2;
    private const int HotkeySettings = 3;
    private const int HotkeyTaken = 1409;
    private const int PairingMinutes = 10;
    private const int BgraBytesPerPixel = 4;
    private const string KeyWelcome = "welcome.done";
    private const string KeyLauncher = "hotkey.launcher";
    private const string KeyClipboard = "hotkey.clipboard";
    private const string KeyHistory = "history.limit";
    private const string KeyRetention = "history.retentionDays";
    private const string KeySort = "apps.sort";
    private const string KeyServer = "sync.server";
    private const string KeyWebClient = "sync.webClient";
    private const string KeyProtected = "sync.protected";
    private const string KeyPendingServer = "sync.pendingServer";
    private const string KeyPendingProtected = "sync.pendingProtected";
    private const string KeyRecoverySeen = "sync.recoverySeen";
    private const string KeyPaused = "capture.paused";
    private const string KeyStartup = "start.windows";
    private const string KeyAccent = "theme.accent";
    private const string KeyAppLockEnabled = "app.lock.enabled";
    private const string KeyAppLockTimeout = "app.lock.timeout";
    private const string RunPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValue = "Yank";
    private const string SyncLockedMessage = "Unlock Yank to change sync settings.";

    public static Host Shared { get; } = new();

    private readonly Dictionary<int, string> _binds = [];
    private DispatcherQueue _queue = null!;
    private MessageHook _hook = null!;
    private TrayIcon _tray = null!;
    private HudWindow _hud = null!;
    private Notifier _notifier = null!;
    private LauncherWindow _launcher = null!;
    private ClipboardWindow _clipboard = null!;
    private MenuWindow _menu = null!;
    private YankWindow _yank = null!;
    private PickerWindow _picker = null!;
    private Window _anchor = null!;
    private Entry? _pendingAlias;
    private UISettings _ui = null!;
    private readonly CngDeviceKeyStore _deviceKeys = new();
    private readonly ProtectedGrantStore _grants;
    private AccountKeys? _keys;
    private SyncClient? _client;
    private SyncEngine? _engine;
    private CancellationTokenSource? _syncCts;
    private CancellationTokenSource? _shareCts;
    private long _accountGeneration;
    private readonly object _pendingSeedGate = new();
    private PairingOffer? _offer;
    private CancellationTokenSource? _pairing;
    private DispatcherTimer? _awakeTimer;
    private TimeSpan? _awakeFor;
    private Action? _undo;
    private UndoScope _undoScope;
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
    private int _nextBind = Metrics.BindIdBase;
    private bool _ignoreNext;
    private bool _syncing;
    private bool _serverEndedAccount;
    private string _launcherQuery = "";
    private DispatcherTimer _debounce = null!;

    private Host()
    {
        Database = new YankDatabase(Paths.Database);
        _grants = new ProtectedGrantStore(Database);
    }

    public YankDatabase Database { get; }
    public AppLock Lock { get; } = new();
    public event Action? Changed;
    public bool Quitting { get; private set; }
    public string SyncStatus { get; private set; } = "Not syncing";
    public bool Paused { get; private set; }
    public bool WelcomePending => Database.GetSetting(KeyWelcome) != "1";
    public bool HasAccount => _keys is not null;
    public string Server { get; private set; } = "";
    public string WebClientAddress { get; private set; } = "";
    public string ActiveScope => _keys is null || Server.Length == 0 ? "" : YankDatabase.AccountScope(Server, _keys.AccountId);
    public string? RecoveryKey => _keys is null || Database.GetSetting(KeyRecoverySeen) == "1" ? null : _keys.RecoveryKey;
    public bool HasPendingUndo => _undo is not null;
    public bool IsSyncing => _syncing;
    public bool SyncBusy { get; private set; }
    public string SyncError { get; private set; } = "";
    public bool LauncherRegistered { get; private set; }
    public bool ClipboardRegistered { get; private set; }
    public HotkeyGesture LauncherKey { get; private set; } = HotkeyGesture.LauncherDefault;
    public HotkeyGesture ClipboardKey { get; private set; } = HotkeyGesture.ClipboardDefault;
    public int HistoryLimit { get; private set; } = Metrics.HistoryDefault;
    public int RetentionDays { get; private set; }
    public string AppSort { get; private set; } = "most";
    public bool StartWithWindows { get; private set; }
    public string AccentId { get; private set; } = Accents.Amber.Id;
    public string OfferCode { get; private set; } = "";
    public string OfferStatus { get; private set; } = "";
    public long OfferExpiresAt => _offer?.ExpiresAt ?? 0;
    public string OfferQrPayload => _offer is null ? "" : $"yank-pair:{_offer.ServerAddress}#{_offer.Code.Replace("-", "", StringComparison.Ordinal)}";
    public bool OfferAwaitingConfirmation { get; private set; }
    public bool OfferWaitingForDevice { get; private set; }
    public string JoinConfirmation { get; private set; } = "";
    public long JoinExpiresAt { get; private set; }
    public bool FilesOnly { get; private set; }
    public Native.CaretPlace Caret { get; private set; }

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
        _launcher = new LauncherWindow(this);
        _clipboard = new ClipboardWindow(this);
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

            _clipboard.Refresh();
            _launcher.Refresh();
            RefreshJumpList();
            Changed?.Invoke();
        };
        _tray = new TrayIcon(_hook.Handle);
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

    public void BeginAlias(Entry entry)
    {
        _pendingAlias = entry;
        ShowLauncher();
    }

    public Entry? TakeAlias()
    {
        var entry = _pendingAlias;
        _pendingAlias = null;
        return entry;
    }

    public void ShowLauncher(bool filesOnly = false)
    {
        if (WelcomePending)
        {
            _pendingAlias = null;
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        RememberForeground();
        _clipboard.Hide();
        _menu.Hide();
        if (_launcher.IsOpen)
        {
            _launcher.Hide();
        }

        FilesOnly = filesOnly;
        _launcher.Show();
    }

    public void ShowClipboard()
    {
        if (WelcomePending)
        {
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        RememberForeground();
        _launcher.Hide();
        _menu.Hide();
        _clipboard.Show();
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

    public void SetAppLockTimeout(AppLockTimeout timeout)
    {
        Lock.CheckIdleExpiry();
        if (Lock.IsEnabled && Lock.IsLocked)
        {
            Changed?.Invoke();
            return;
        }

        Database.SetSetting(KeyAppLockTimeout, ((int)timeout).ToString(CultureInfo.InvariantCulture));
        Lock.ApplySettings(Lock.IsEnabled, timeout);
    }

    private nint ActiveUnlockWindowHandle()
    {
        if (_clipboard.IsOpen)
        {
            return _clipboard.WindowHandle;
        }

        if (_launcher.IsOpen)
        {
            return _launcher.WindowHandle;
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
        _launcher.Hide();
        _clipboard.Hide();
        _menu.Hide();
        _picker.Hide();
    }

    public void LauncherClosed() => FilesOnly = false;

    public void FinishWelcome()
    {
        Database.SetSetting(KeyWelcome, "1");
        _yank.Hide();
        ShowLauncher();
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
                ShowLauncher();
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
        if (id == HotkeyLauncher)
        {
            if (_launcher.IsOpen)
            {
                _launcher.Hide();
            }
            else
            {
                ShowLauncher();
            }
        }
        else if (id == HotkeyClipboard)
        {
            if (_clipboard.IsOpen)
            {
                _clipboard.Hide();
            }
            else
            {
                ShowClipboard();
            }
        }
        else if (id == HotkeySettings)
        {
            ShowSettings();
        }
        else if (_binds.TryGetValue(id, out var entryId))
        {
            var entry = LauncherSearch.Find(Snapshot(), entryId);
            if (entry is not null)
            {
                RememberForeground();
                Activate(entry, reveal: false, plain: false);
            }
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
            else if (_launcher.IsOpen)
            {
                _launcher.Hide();
            }
            else
            {
                ShowLauncher();
            }

            return;
        }

        if (message is Native.WmRButtonUp or Native.WmContextMenu)
        {
            Native.GetCursorPos(out var cursor);
            _launcher.Hide();
            _clipboard.Hide();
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
    }

    public void TogglePause()
    {
        Paused = !Paused;
        Database.SetSetting(KeyPaused, Paused ? "1" : "0");
        _tray.SetPaused(Paused);
        RefreshJumpList();
        Changed?.Invoke();
    }

    public void IgnoreNext()
    {
        _ignoreNext = true;
        ShowHud("The next copy will be ignored.", undo: false);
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
        _awakeTimer?.Stop();
        Lock.Stop();
        Native.SetThreadExecutionState(Native.EsContinuous);
        foreach (var id in new[] { HotkeyLauncher, HotkeyClipboard, HotkeySettings }.Concat(_binds.Keys))
        {
            Native.UnregisterHotKey(_hook.Handle, id);
        }

        _tray.Remove();
        _hook.Stop();
        _client?.Dispose();
        _deviceKeys.Dispose();
        Database.Dispose();
        Application.Current.Exit();
    }

    public IReadOnlyList<Entry> Search(string text)
    {
        _launcherQuery = text;
        Lock.CheckIdleExpiry();
        var found = LauncherSearch.Query(Snapshot(), text);
        if (!FilesOnly)
        {
            if (Lock.IsLocked && text.Trim().Length == 0 && Database.HasLiveClips())
            {
                var withLocked = new List<Entry>(found.Count + 1);
                withLocked.AddRange(found);
                withLocked.Add(new Entry
                {
                    Id = "applock:clips",
                    Kind = EntryKind.Command,
                    Group = ResultGroup.Clips,
                    Title = "Locked clips",
                    Detail = "Unlock",
                    Payload = "applock.unlock",
                    Section = "Clips",
                });
                return withLocked;
            }

            return found;
        }

        var files = found.Where(entry => entry.Kind == EntryKind.File).ToList();
        var query = text.Trim();
        if (files.Count == 0 && query.Length > 0)
        {
            files.Add(new Entry
            {
                Id = "search-ms:" + query,
                Kind = EntryKind.File,
                Group = ResultGroup.Files,
                Title = "Search files for \"" + query + "\"",
                Payload = query,
                Section = "Files",
            });
        }

        return files;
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

            if (Lock.IsLocked && entry.Kind is EntryKind.Clip or EntryKind.Snippet)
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
                        PasteText(snippet.Body);
                    }

                    return;
                case EntryKind.Emoji:
                case EntryKind.Calculation:
                    PasteText(entry.Payload);
                    return;
                case EntryKind.File:
                    if (entry.Id.StartsWith("search-ms:", StringComparison.Ordinal))
                    {
                        Open("search-ms:query=" + Uri.EscapeDataString(entry.Payload));
                    }
                    else if (reveal)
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
                    Run(entry.Payload);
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

    public IReadOnlyList<RowAction> Actions(Entry entry, string query, Action startAlias, Action startKey)
    {
        var actions = new List<RowAction>();
        if (entry.Kind is EntryKind.Clip or EntryKind.Snippet or EntryKind.Emoji or EntryKind.Calculation)
        {
            actions.Add(new RowAction { Title = "Paste", Accelerator = "Enter", Run = () => Activate(entry, false, false) });
            actions.Add(new RowAction { Title = "Paste plain", Accelerator = "Shift+Enter", Run = () => Activate(entry, false, true) });
        }
        else
        {
            actions.Add(new RowAction { Title = "Open", Accelerator = "Enter", Run = () => Activate(entry, false, false) });
        }

        var clip = entry.Kind == EntryKind.Clip ? Database.FindClip(entry.Payload) : null;
        if (entry.Kind == EntryKind.File || clip?.Kind == "files")
        {
            actions.Add(new RowAction { Title = "Show in File Explorer", Accelerator = "Ctrl+Enter", Run = () => Activate(entry, true, false) });
            var path = entry.Kind == EntryKind.File ? entry.Payload : FirstPath(clip!);
            actions.Add(new RowAction { Title = "Copy path", Accelerator = "Ctrl+Shift+C", Run = () => CopyText(path, false) });
        }

        actions.Add(new RowAction { Title = "Give it a key…", Run = startKey });
        actions.Add(new RowAction { Title = "Give it an alias…", Run = startAlias });
        if (clip is not null)
        {
            actions.Add(new RowAction
            {
                Title = clip.Pinned ? "Unpin" : "Pin",
                Accelerator = "Ctrl+Shift+P",
                Run = () => TogglePin(entry),
            });
            if (clip.Kind is "text" or "link")
            {
                actions.Add(new RowAction { Title = "Keep as snippet", Run = () => KeepSnippet(clip) });
            }

            if (HasAccount && CanShare(clip))
            {
                actions.Add(new RowAction { Title = "Share link (Opens once · expires in 7 days)", Run = () => Share(clip, TimeSpan.FromDays(7), true) });
                actions.Add(new RowAction { Title = "Share for 1 day", Run = () => Share(clip, TimeSpan.FromDays(1), false) });
                actions.Add(new RowAction { Title = "Share for 7 days", Run = () => Share(clip, TimeSpan.FromDays(7), false) });
            }
        }

        if (query.Trim().Length > 0)
        {
            actions.Add(new RowAction { Title = "Keep as top result", Run = () => SetTop(query, entry.Id) });
        }

        if (entry.Kind is EntryKind.Clip or EntryKind.Snippet)
        {
            actions.Add(new RowAction { Title = "Delete", Accelerator = "Shift+Del", Danger = true, Run = () => DeleteEntry(entry) });
        }

        return actions;
    }

    public void Run(string commandId)
    {
        switch (commandId)
        {
            case CommandCatalog.LauncherId:
                ShowLauncher();
                break;
            case CommandCatalog.ClipboardId:
                ShowClipboard();
                break;
            case CommandCatalog.SettingsId:
                HidePanels();
                ShowSettings();
                break;
            case CommandCatalog.PauseId:
                TogglePause();
                break;
            case CommandCatalog.IgnoreId:
                IgnoreNext();
                break;
            case CommandCatalog.SequenceId:
                PasteSequence();
                break;
            case CommandCatalog.QuitId:
                Quit();
                break;
            case "grabText":
                GrabText();
                break;
            case "pickColour":
                PickColour();
                break;
            case "translate":
                Translate();
                break;
            case "awakeOneHour":
                KeepAwake(TimeSpan.FromHours(1));
                break;
            case "awakeThreeHours":
                KeepAwake(TimeSpan.FromHours(3));
                break;
            case "awakeUntilOff":
                KeepAwake(null);
                break;
            case "allowSleep":
                AllowSleep();
                break;
            case "searchFiles":
                ShowLauncher(filesOnly: true);
                break;
            case "webSearch":
                var query = _launcherQuery.Trim().TrimStart('>');
                if (query.Length == 0)
                {
                    ShowLauncher();
                }
                else
                {
                    Open("https://www.bing.com/search?q=" + Uri.EscapeDataString(query));
                    HidePanels();
                }

                break;
            default:
                ShowHud("That command is not available.", undo: false);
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
            ArmPendingDeletionUndo();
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
            ArmPendingDeletionUndo();
        }

        AfterLocalChange();
    }

    private void ArmPendingDeletionUndo()
    {
        var count = _pendingDeletedClips.Count + _pendingDeletedSnippets.Count;
        if (count == 0)
        {
            return;
        }

        var undoLabel = count == 1
            ? "Deleted · Ctrl+Z"
            : $"{count.ToString(CultureInfo.InvariantCulture)} deleted · Ctrl+Z";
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

    public void TogglePin(Entry entry)
    {
        var clip = Database.FindClip(entry.Payload);
        if (clip is null || clip.Deleted)
        {
            return;
        }

        var was = clip.Pinned;
        var now = NowMillis();
        clip.Pinned = !was;
        clip.PinnedAt = now;
        clip.Changed = now;
        Database.SaveLocalClip(clip, ActiveScope);
        if (_pendingDeletedClips.Count > 0 || _pendingDeletedSnippets.Count > 0)
        {
            ShowHud(clip.Pinned ? "Pinned." : "Unpinned.", undo: false);
        }
        else
        {
            ArmUndo((clip.Pinned ? "Pinned" : "Unpinned") + " · Ctrl+Z", UndoScope.Clip, () =>
            {
                var current = Database.FindClip(clip.Id);
                if (current is null || current.Deleted)
                {
                    return;
                }

                var undoAt = NowMillis();
                current.Pinned = was;
                current.PinnedAt = undoAt;
                current.Changed = undoAt;
                Database.SaveLocalClip(current, ActiveScope);
                AfterLocalChange();
            });
        }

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

    public bool SetLauncherKey(HotkeyGesture gesture)
    {
        var previous = LauncherKey;
        var previousRegistered = LauncherRegistered;
        if (!TryRegister(HotkeyLauncher, gesture))
        {
            LauncherRegistered = previousRegistered && TryRegister(HotkeyLauncher, previous);
            if (!LauncherRegistered && gesture.Text == HotkeyGesture.LauncherDefault.Text)
            {
                LauncherKey = gesture;
                Database.SetSetting(KeyLauncher, gesture.Text);
            }

            Changed?.Invoke();
            ShowHud("Windows is using " + gesture.Text + ".", undo: false);
            return false;
        }

        LauncherKey = gesture;
        LauncherRegistered = true;
        Database.SetSetting(KeyLauncher, gesture.Text);
        Changed?.Invoke();
        return true;
    }

    public bool SetClipboardKey(HotkeyGesture gesture)
    {
        var previous = ClipboardKey;
        var previousRegistered = ClipboardRegistered;
        if (!TryRegister(HotkeyClipboard, gesture))
        {
            ClipboardRegistered = previousRegistered && TryRegister(HotkeyClipboard, previous);
            Changed?.Invoke();
            ShowHud("Windows is using " + gesture.Text + ".", undo: false);
            return false;
        }

        ClipboardKey = gesture;
        ClipboardRegistered = true;
        Database.SetSetting(KeyClipboard, gesture.Text);
        Changed?.Invoke();
        return true;
    }

    public bool TryBind(Entry entry, HotkeyGesture gesture)
    {
        var id = _nextBind++;
        if (!TryRegister(id, gesture))
        {
            ShowHud("Windows is using " + gesture.Text + ".", undo: false);
            return false;
        }

        Database.SetSetting("bind." + gesture.Text, entry.Id);
        _binds[id] = entry.Id;
        ShowHud(gesture.Text + " opens it.", undo: false);
        return true;
    }

    public void SetAlias(string alias, string entryId)
    {
        var key = alias.Trim().ToLowerInvariant();
        if (key.Length == 0)
        {
            return;
        }

        Database.SetSetting("alias." + key, entryId);
        ShowHud("Alias saved.", undo: false);
        RefreshOpen();
    }

    public void SetTop(string query, string entryId)
    {
        var key = query.Trim().ToLowerInvariant();
        if (key.Length == 0)
        {
            return;
        }

        Database.SetSetting("top." + key, entryId);
        ShowHud("Kept as the top result.", undo: false);
        RefreshOpen();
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

    public int CountExcessClips(int limit) => Database.CountClipsExceedingLimit(limit);

    public int CountOlderClips(int days) =>
        days <= 0 ? 0 : Database.CountClipsOlderThan(NowMillis() - days * 86_400_000L);

    public void SetHistoryLimit(int limit)
    {
        HistoryLimit = Math.Clamp(limit, 1, Metrics.HistoryLimitMax);
        Database.SetSetting(KeyHistory, HistoryLimit.ToString(CultureInfo.InvariantCulture));
        Database.TrimHistory(HistoryLimit, ActiveScope);
        AfterLocalChange();
    }

    public void SetRetentionDays(int days)
    {
        RetentionDays = days is 7 or 30 or 90 ? days : 0;
        Database.SetSetting(KeyRetention, RetentionDays.ToString(CultureInfo.InvariantCulture));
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

    public void OpenUrl(string url)
    {
        try
        {
            Open(url);
        }
        catch (Exception ex)
        {
            Log.Write("Open", ex);
            ShowHud(ex.Message, undo: false);
        }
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

        var pruned = Database.PruneOlderThan(NowMillis() - RetentionDays * 86_400_000L, ActiveScope);
        if (pruned > 0)
        {
            ScheduleSync();
            RefreshOpen();
            RefreshJumpList();
        }
    }

    public void SetAppSort(string sort)
    {
        AppSort = sort is "recent" or "name" ? sort : "most";
        Database.SetSetting(KeySort, AppSort);
        RefreshOpen();
        Changed?.Invoke();
    }

    public void SetAccent(string id)
    {
        var accent = Accents.FromId(id);
        AccentId = accent.Id;
        Database.SetSetting(KeyAccent, AccentId);
        Theme.SetAccent(accent);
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

    public void CreateAccount(string server, string enrol)
    {
        if (RequireUnlocked(SyncLockedMessage))
        {
            _ = CreateAccountAsync(server, enrol);
        }
    }

    public void Join(string server, string code)
    {
        if (RequireUnlocked(SyncLockedMessage))
        {
            _ = JoinAsync(server, code);
        }
    }

    public void UseRecovery(string server, string recovery)
    {
        if (RequireUnlocked(SyncLockedMessage))
        {
            _ = RecoveryAsync(server, recovery);
        }
    }

    public IReadOnlyList<SyncRequestHeader> LoadSyncHeaders(string server) =>
        Lock.IsLocked ? [] : _grants.LoadHeaders(server);

    public void SaveSyncHeaders(string server, IReadOnlyList<SyncRequestHeader> headers)
    {
        if (Lock.IsLocked)
        {
            throw new InvalidOperationException(SyncLockedMessage);
        }

        _grants.SaveHeaders(server, headers);
    }

    public bool CopyRecoveryKey()
    {
        if (RecoveryKey is not string recovery || !RequireUnlocked("Unlock Yank to copy your recovery key."))
        {
            return false;
        }

        return CopyTextSafe(recovery, excludeFromHistory: true);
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

    public void BeginOffer(string server)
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
            var offer = Pairing.CreateOffer(server.Length == 0 ? Server : server, NowSeconds());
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
        OfferStatus = "Waiting for the other device…";
        OfferAwaitingConfirmation = false;
        OfferWaitingForDevice = false;
        _pairing = new CancellationTokenSource(TimeSpan.FromMinutes(PairingMinutes));
        _ = PollOffer(_offer, _pairing.Token);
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
        _ = Task.Run(async () =>
        {
            try
            {
                var result = await engine.SyncOnceAsync(token).ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    if (generation != _accountGeneration)
                    {
                        return;
                    }

                    _syncing = false;
                    _serverEndedAccount = false;
                    if (result.Issues.Count > 0)
                    {
                        foreach (var issue in result.Issues)
                        {
                            Log.Write("Sync", new InvalidOperationException(issue));
                        }

                        SyncStatus = result.Issues.Count == 1
                            ? "Synced with 1 issue: " + result.Issues[0]
                            : "Synced with " + result.Issues.Count.ToString(CultureInfo.InvariantCulture) + " issues.";
                    }
                    else
                    {
                        SyncStatus = "Synced just now";
                    }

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
                    if (ex is AccountUnknownException || ex is SyncException { Status: 410 })
                    {
                        _serverEndedAccount = true;
                    }

                    if (!Quitting)
                    {
                        SyncStatus = ex.Message;
                        Changed?.Invoke();
                    }
                });
            }
        });
    }

    public void RecoverySaved()
    {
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
        Server = "";
        SyncStatus = "Not syncing";
        try
        {
            _grants.EndAccount();
            ClearPendingSeed();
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

    public IReadOnlyList<(string Name, string Platform)> PairedDevices()
    {
        var scope = ActiveScope;
        if (scope.Length == 0)
        {
            return [];
        }

        var rows = new List<(string Name, string Platform)>();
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
                rows.Add((name, SyncDeviceRecord.PlatformLabel(device.Platform)));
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

        if (string.IsNullOrWhiteSpace(WebClientAddress))
        {
            ShowHud("Set a web client address in Sync settings before sharing links.", undo: false);
            return;
        }

        var engine = _engine;
        var webClient = WebClientAddress;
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
                        _ = Task.Run(async () =>
                        {
                            try
                            {
                                await engine.DeleteShare(created.Id, CancellationToken.None).ConfigureAwait(false);
                            }
                            catch (Exception ex)
                            {
                                Log.Write("Share", ex);
                            }
                        });
                        return;
                    }

                    CopyText(created.Link, excludeFromHistory: true);
                    ShowHud("Link copied.", undo: false);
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
        if (hwnd == 0 || IsOurs(hwnd))
        {
            return;
        }

        _pasteTarget = hwnd;
        Caret = Native.ReadCaret();
    }

    public void OnClipboard()
    {
        if (Quitting || Environment.TickCount64 < _suppressUntil)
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

        if (Native.ClipboardSequence() != sequence || excluded)
        {
            return;
        }

        if (_ignoreNext)
        {
            _ignoreNext = false;
            ShowHud("Ignored that copy.", undo: false);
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
            };
            TextCapturePlan.Apply(existing, body);
        }
        else
        {
            existing.Title = title.Length == 0 ? "Clip" : title;
            existing.Created = now;
            existing.Changed = now;
            existing.DeviceOrigin = deviceOrigin;
        }

        existing.SourceApp = source;
        Database.SaveLocalClip(existing, ActiveScope);
        Database.TrimHistory(HistoryLimit, ActiveScope);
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
            };
        }
        else
        {
            existing.Created = now;
            existing.Changed = now;
            existing.DeviceOrigin = deviceOrigin;
        }

        existing.SourceApp = source;
        Database.SaveLocalClip(existing, ActiveScope);
        Database.TrimHistory(HistoryLimit, ActiveScope);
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
        Database.TrimHistory(HistoryLimit, ActiveScope);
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
        var hwnd = _pasteTarget;
        HidePanels();
        _ = GrabAsync(hwnd);
    }

    private async Task GrabAsync(nint hwnd)
    {
        try
        {
            var text = await ScreenText.Read(hwnd);
            _queue.TryEnqueue(() =>
            {
                if (text.Trim().Length == 0)
                {
                    ShowHud("No text was found.", undo: false);
                    return;
                }

                StoreText("", text);
                PasteText(text);
            });
        }
        catch (Exception ex)
        {
            Log.Write("Grab", ex);
            _queue.TryEnqueue(() => ShowHud(ex.Message, undo: false));
        }
    }

    private void PickColour()
    {
        RememberForeground();
        HidePanels();
        _picker.Show();
    }

    private void Translate()
    {
        var text = _launcherQuery.Trim();
        if (text.StartsWith('>'))
        {
            text = "";
        }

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

    private void KeepAwake(TimeSpan? duration)
    {
        Native.SetThreadExecutionState(Native.EsContinuous | Native.EsSystemRequired | Native.EsDisplayRequired);
        _awakeFor = duration;
        _awakeTimer?.Stop();
        if (duration is null)
        {
            ShowHud("Awake until turned off.", undo: false);
            return;
        }

        _awakeTimer = new DispatcherTimer { Interval = duration.Value };
        _awakeTimer.Tick += (_, _) =>
        {
            _awakeTimer?.Stop();
            Native.SetThreadExecutionState(Native.EsContinuous);
            _notifier.Show("Awake ended", [new ToastAction { Title = "Keep awake", Id = "awake" }, new ToastAction { Title = "Allow sleep", Id = "sleep" }]);
        };
        _awakeTimer.Start();
        ShowHud("Awake.", undo: false);
    }

    private void AllowSleep()
    {
        _awakeTimer?.Stop();
        Native.SetThreadExecutionState(Native.EsContinuous);
        ShowHud("Sleep is allowed.", undo: false);
    }

    private async Task CreateAccountAsync(string server, string enrol)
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
        try
        {
            if (string.IsNullOrWhiteSpace(enrol))
            {
                throw new InvalidOperationException("Enter the server's enrolment token.");
            }

            var createdKeys = ReservePendingSeed(server);
            keys = createdKeys;
            client = OpenAccountClient(server, createdKeys);
            client.AccountAccepted = origin => PersistAcceptedSeed(origin, createdKeys);
            await client.Info(CancellationToken.None).ConfigureAwait(false);
            await client.CreateAccount(enrol.Trim(), CancellationToken.None).ConfigureAwait(false);
            PersistAcceptedSeed(client.Origin, createdKeys);
            await SyncEngine.WriteAccountMarkerAsync(client, CancellationToken.None).ConfigureAwait(false);
            var engine = new SyncEngine(Database, client, client.DeviceName, onError: Log.Write);
            var state = Database.GetSyncAccountState(engine.Scope);
            Database.SaveSyncAccountState(engine.Scope, state with { MarkerReady = true });
            await engine.RegisterInboxKeyAsync(CancellationToken.None).ConfigureAwait(false);
            await engine.RegisterDeviceAsync(null, CancellationToken.None).ConfigureAwait(false);
            var origin = client.Origin;
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = "";
                SaveAccount(origin, createdKeys, seen: false);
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

    private async Task RecoveryAsync(string server, string recovery)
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
        try
        {
            var account = AccountKeys.FromRecoveryKey(recovery);
            keys = account;
            client = OpenAccountClient(server, account);
            await client.Info(CancellationToken.None).ConfigureAwait(false);
            await client.SignIn(CancellationToken.None).ConfigureAwait(false);
            await SyncEngine.VerifyAccountMarkerAsync(client, CancellationToken.None).ConfigureAwait(false);
            var engine = new SyncEngine(Database, client, client.DeviceName, onError: Log.Write);
            await engine.RegisterDeviceAsync(null, CancellationToken.None).ConfigureAwait(false);
            var origin = client.Origin;
            _queue.TryEnqueue(() =>
            {
                SyncBusy = false;
                SyncError = "";
                SaveAccount(origin, account, seen: true);
                SyncNow();
            });
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
            if (client is not null && keys is not null)
            {
                AbandonAttempt(client.Origin, keys);
            }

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

    private async Task JoinAsync(string server, string code)
    {
        if (SyncBusy)
        {
            return;
        }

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
            var keys = Pairing.KeysFor(parsed.Commitment);
            var now = NowSeconds();
            var expiresAt = now + SyncCrypto.PairingWindowSeconds;
            if (!Database.TryConsumePairing("join", SyncCrypto.Hex(keys.Id), expiresAt, now))
            {
                throw new InvalidOperationException("That pairing code has already been used.");
            }

            secret = SyncCrypto.Random(SyncCrypto.X25519Size);
            var publicKey = SyncCrypto.X25519Public(secret);
            mlkemSeed = parsed.Capability == PostQuantum.HybridCapability && PostQuantum.MlKemWorks
                ? PostQuantum.GenerateMlKemSeed()
                : [];
            var mlkemPublic = mlkemSeed.Length == 0 ? [] : PostQuantum.MlKemPublic(mlkemSeed);
            var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
            var request = Pairing.SealRequest(keys, canonicalServer, publicKey, nonce, mlkemPublic);
            var requestHash = SyncCrypto.Sha256(request);
            var confirmation = Pairing.Confirmation(keys, canonicalServer, publicKey, mlkemPublic);

            relayClient = new SyncClient(canonicalServer, AccountKeys.CreateNew(), requestHeaders: _grants.LoadHeaders);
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
                        ShowHud("Paired with your account.", undo: false);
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
            client = new SyncClient(offer.ServerAddress, AccountKeys.CreateNew(), requestHeaders: _grants.LoadHeaders);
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
            var sealedSeed = Pairing.SealSeed(activeKeys.Seed, offer, keys, approval.RecipientPublicKey, approval.MlKemPublicKey, approval.RequestMessage, ephemeral);
            var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
            var response = Pairing.SealResponse(offer, keys, approval.RecipientPublicKey, approval.RequestMessage, sealedSeed, nonce);

            if (NowSeconds() >= offer.ExpiresAt)
            {
                throw new InvalidOperationException("That pairing code has expired.");
            }

            await client.PostPairing("response", SyncCrypto.Hex(keys.Id), response, token).ConfigureAwait(false);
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
                var pairedDeviceId = await engine.FindPairedDeviceAsync(approval.RequestHash, token).ConfigureAwait(false);
                if (pairedDeviceId is not null)
                {
                    _queue.TryEnqueue(() =>
                    {
                        CancelPairing();
                        ShowHud("Device paired.", undo: false);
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

    private SyncClient OpenAccountClient(string server, AccountKeys keys) =>
        new(server, keys, deviceKeys: _deviceKeys, grants: _grants, requestHeaders: _grants.LoadHeaders);

    // The server already has this account, so a later sign-in failure must not drop the seed.
    private void PersistAcceptedSeed(string server, AccountKeys keys)
    {
        Database.SetSetting(KeyServer, ServerAddress.Canonical(server));
        Database.SetSetting(KeyProtected, Secrets.Protect(keys.Seed));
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
            Database.SetSetting(KeyPendingProtected, Secrets.Protect(created.Seed));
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
            return AccountKeys.FromSeed(plain);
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
        Database.SetSetting(KeyProtected, Secrets.Protect(keys.Seed));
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
                _keys = AccountKeys.FromSeed(plain);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
            }

            Server = ServerAddress.Canonical(server);
            Connect();
        }
        catch (Exception ex)
        {
            Log.Write("Sync", ex);
            SyncStatus = ex.Message;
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
    }

    private void CancelActiveSync()
    {
        _accountGeneration++;
        _syncing = false;
        _syncCts?.Cancel();
        _syncCts?.Dispose();
        _syncCts = null;
    }

    private void LoadSettings()
    {
        Paused = Database.GetSetting(KeyPaused) == "1";
        AppSort = Database.GetSetting(KeySort) ?? "most";
        StartWithWindows = Database.GetSetting(KeyStartup) == "1";
        var savedAccent = Accents.FromId(Database.GetSetting(KeyAccent));
        AccentId = savedAccent.Id;
        Theme.SetAccent(savedAccent);
        if (int.TryParse(Database.GetSetting(KeyHistory), out var limit))
        {
            HistoryLimit = Math.Clamp(limit, 1, Metrics.HistoryLimitMax);
        }

        if (int.TryParse(Database.GetSetting(KeyRetention), out var retention) && retention is 0 or 7 or 30 or 90)
        {
            RetentionDays = retention;
        }

        LauncherKey = ParseGesture(Database.GetSetting(KeyLauncher), HotkeyGesture.LauncherDefault);
        ClipboardKey = ParseGesture(Database.GetSetting(KeyClipboard), HotkeyGesture.ClipboardDefault);
        var lockEnabled = Database.GetSetting(KeyAppLockEnabled) == "1";
        var lockTimeout = AppLockTimeoutMeta.Parse(Database.GetSetting(KeyAppLockTimeout));
        Lock.Configure(lockEnabled, lockTimeout);
    }

    private void RegisterSavedHotkeys()
    {
        LauncherRegistered = TryRegister(HotkeyLauncher, LauncherKey);
        ClipboardRegistered = TryRegister(HotkeyClipboard, ClipboardKey);
        if (!ClipboardRegistered)
        {
            Log.Write("Hotkey", new InvalidOperationException(ClipboardKey.Text + " is already in use."));
        }

        if (!TryRegister(HotkeySettings, HotkeyGesture.SettingsDefault))
        {
            Log.Write("Hotkey", new InvalidOperationException("Ctrl+, is already in use."));
        }

        foreach (var (key, value) in Database.ListSettings())
        {
            if (!key.StartsWith("bind.", StringComparison.Ordinal))
            {
                continue;
            }

            try
            {
                var gesture = HotkeyGesture.Parse(key["bind.".Length..]);
                var id = _nextBind++;
                if (TryRegister(id, gesture))
                {
                    _binds[id] = value;
                }
            }
            catch (Exception ex)
            {
                Log.Write("Hotkey", ex);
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

    private void KeepSnippet(ClipRecord clip)
    {
        var now = NowMillis();
        Database.SaveLocalSnippet(new SnippetRecord
        {
            Id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize)),
            CreatedAt = now,
            Name = clip.Title,
            NameChangedAt = now,
            Body = clip.FullText,
            TextChangedAt = now,
            Keyword = "",
            KeywordChangedAt = now,
            Deleted = false,
            DeletedChangedAt = now,
        }, ActiveScope);
        ShowHud("Kept as a snippet.", undo: false);
        AfterLocalChange();
    }

    private void ArmUndo(string label, UndoScope scope, Action undo)
    {
        _undo = undo;
        _undoScope = scope;
        _hud.Show(label, Undo);
    }

    private void AfterLocalChange()
    {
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
        if (_launcher.IsOpen)
        {
            _launcher.Refresh();
        }

        if (_clipboard.IsOpen)
        {
            _clipboard.Refresh();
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

        var tops = new Dictionary<string, string>();
        var aliases = new Dictionary<string, string>();
        foreach (var (key, value) in Database.ListSettings())
        {
            if (key.StartsWith("top.", StringComparison.Ordinal))
            {
                tops[key["top.".Length..]] = value;
            }
            else if (key.StartsWith("alias.", StringComparison.Ordinal))
            {
                aliases[key["alias.".Length..]] = value;
            }
        }

        return new Library
        {
            Clips = Lock.IsLocked ? [] : Database.ListLiveClips(),
            Snippets = Lock.IsLocked ? [] : Database.ListSnippets(),
            Apps = _apps,
            Files = _files,
            Usage = usage,
            AppSort = AppSort,
            Tops = tops,
            Aliases = aliases,
        };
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

    private bool IsOurs(nint hwnd) => hwnd == Chrome.Handle(_anchor) || hwnd == Chrome.Handle(_launcher.Window) || hwnd == Chrome.Handle(_clipboard.Window) || hwnd == Chrome.Handle(_menu.Window) || hwnd == Chrome.Handle(_yank.Window) || hwnd == Chrome.Handle(_picker.Window);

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
