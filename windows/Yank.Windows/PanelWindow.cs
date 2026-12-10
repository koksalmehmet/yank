// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Storage;
using Windows.System;

namespace Yank.Windows;

internal sealed class PanelWindow
{
    private const double OpenScale = 0.98;
    private const double SheetWidth = 360;
    private const double SheetHeight = 360;
    private const double EmptyBodyHeight = 96;
    private const string SearchGlyph = "";
    private const string PauseGlyph = "";
    private const string EmptyMessage = "Copy something. It shows up here.";
    private const double SearchInsetStart = 22;
    private const double SearchInsetEnd = 10;
    private const double SearchGap = 14;
    private const double SearchIconOpacity = 0.8;

    private readonly Host _host;
    private readonly Window _window = new() { Title = "Yank" };
    private readonly TextBox _query = new();
    private readonly ResultList _results = new();
    private readonly ActionMenu _actions = new();
    private readonly ScrollViewer _resultsScroll;
    private readonly TextBlock _emptyText;
    private readonly Border _pausedBanner;
    private readonly Grid _sheet;
    private readonly TextBox _sheetName = new();
    private readonly TextBox _sheetKeyword = new();
    private readonly TextBox _sheetGroup = new();
    private readonly TextBlock _sheetTitle = Widgets.Text("Rename", TypeScale.Body, strong: true);
    private readonly PanelReader _reader;
    private readonly PanelPage _page;
    private readonly TextBlock _sheetHelp;
    private readonly TextBlock _sheetError;
    private readonly Border _preview;
    private readonly TextBlock _previewTitle;
    private readonly TextBlock _previewText;
    private readonly TextBlock _previewVerb = Widgets.Text("Paste", TypeScale.Small, strong: true);
    private readonly ScaleTransform _scale = new() { ScaleX = 1, ScaleY = 1 };
    private readonly Spring _height;
    private DispatcherTimer? _fade;
    private Entry? _saving;
    private bool _open;
    private long _shownAt;
    private int _lastUnlockSequence;

    public PanelWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Panel);
        _query.FontFamily = Theme.Sans;
        _query.FontSize = TypeScale.Large;
        _query.UseSystemFocusVisuals = true;
        Widgets.Bare(_query, Theme.OnGround, Theme.OnGroundMuted);
        _query.Padding = new Thickness(0);
        _query.MinHeight = 0;
        _query.VerticalAlignment = VerticalAlignment.Center;
        _query.PlaceholderText = "Search";
        AutomationProperties.SetName(_query, "Search");
        _query.TextChanged += (_, _) => ShowResults(scrollToSelection: true);
        _query.PreviewKeyDown += (_, args) => OnKey(args);

        var searchIcon = new TextBlock
        {
            Text = SearchGlyph,
            FontFamily = Theme.Icons,
            FontSize = Metrics.SearchIconSize,
            Foreground = Theme.OnGround,
            Opacity = SearchIconOpacity,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var field = new Grid { Height = Metrics.FieldHeight, Padding = new Thickness(SearchInsetStart, 0, SearchInsetEnd, 0) };
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        field.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        field.Children.Add(searchIcon);
        Grid.SetColumn(_query, 1);
        _query.Margin = new Thickness(SearchGap, 0, SearchGap, 0);
        field.Children.Add(_query);
        var tile = Widgets.Tile(Metrics.TileSize);
        Grid.SetColumn(tile, 2);
        field.Children.Add(tile);
        var fieldLayer = new Grid();
        fieldLayer.Children.Add(field);
        var fieldBar = new Border
        {
            Child = fieldLayer,
            Background = Theme.Ground,
            CornerRadius = new CornerRadius(Radius.Identity),
        };

        _pausedBanner = PausedBanner();
        _results.RowInvoked += () => Invoke(reveal: false, plain: false);
        _resultsScroll = new ScrollViewer
        {
            Content = _results,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(0, Metrics.PanelInset, 0, Metrics.PanelInset),
        };
        _resultsScroll.ViewChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _resultsScroll.SizeChanged += (_, _) => _results.NoteVisible(_resultsScroll.VerticalOffset, _resultsScroll.ViewportHeight);
        _results.ScrollTo += offset => _resultsScroll.ChangeView(null, offset, null, true);

        _emptyText = Widgets.Text(EmptyMessage, TypeScale.Small, secondary: true);
        _emptyText.HorizontalAlignment = HorizontalAlignment.Center;
        _emptyText.VerticalAlignment = VerticalAlignment.Center;
        _emptyText.Visibility = Visibility.Collapsed;

        _sheetHelp = Widgets.Text("", TypeScale.Small, secondary: true);
        _sheetError = Widgets.Text("", TypeScale.Small);
        _sheetError.Foreground = Theme.Danger;
        _sheetError.Visibility = Visibility.Collapsed;
        _sheet = BuildSheet();
        _sheet.Visibility = Visibility.Collapsed;

        _previewTitle = Widgets.Text("", TypeScale.Small, strong: true);
        _previewText = Widgets.Text("", TypeScale.Small);
        _previewText.TextWrapping = TextWrapping.Wrap;
        _previewText.TextTrimming = TextTrimming.None;
        _previewText.VerticalAlignment = VerticalAlignment.Top;
        _preview = BuildPreview();
        _preview.Visibility = Visibility.Collapsed;
        _reader = new PanelReader(content => _host.SummariseSaved(content.Id), _host.OpenAddress, _host.ToggleReadAloud, CloseReader, id => _host.SuggestGroup(id), CopyNotes, () => _host.AgentChoices().Where(tool => tool != _host.ChosenAgent).ToArray(), (id, tool) => _host.SummariseSaved(id, tool));
        fieldLayer.Children.Add(_reader.Header);
        _page = new PanelPage(ClosePage);
        fieldLayer.Children.Add(_page.Header);
        _host.ReadingChanged += () => _reader.SetReading(_reader.Content is { } shown && _host.IsReadingAloud(shown.Id));
        _host.ReadRequested += entry =>
        {
            if (_open)
            {
                _ = ReadAsync(entry, explicitRead: true);
            }
        };

        var body = new Grid { AllowDrop = true };
        body.DragOver += (_, args) =>
        {
            if (args.DataView.Contains(StandardDataFormats.StorageItems))
            {
                args.AcceptedOperation = DataPackageOperation.Copy;
                args.DragUIOverride.Caption = "Add to Yank";
            }
        };
        body.Drop += async (_, args) =>
        {
            if (!args.DataView.Contains(StandardDataFormats.StorageItems))
            {
                return;
            }

            var items = await args.DataView.GetStorageItemsAsync();
            var paths = items.OfType<StorageFile>().Select(static file => file.Path).Where(static path => path.Length > 0).ToArray();
            if (paths.Length > 0)
            {
                await _host.DropFilesAsync(paths);
            }
        };
        body.Children.Add(_resultsScroll);
        body.Children.Add(_emptyText);
        body.Children.Add(_preview);
        body.Children.Add(_reader.Element);
        body.Children.Add(_page.Element);
        body.Children.Add(_sheet);
        body.Children.Add(_actions.Popup);

        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.Children.Add(fieldBar);
        Grid.SetRow(_pausedBanner, 1);
        root.Children.Add(_pausedBanner);
        Grid.SetRow(body, 2);
        root.Children.Add(body);
        root.RenderTransform = _scale;
        root.RenderTransformOrigin = new Point(0.5, 0);
        _window.Content = new Border
        {
            Background = Theme.Card,
            CornerRadius = new CornerRadius(Radius.Block),
            Padding = new Thickness(Metrics.PanelPadding),
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Child = root,
        };
        _height = new Spring(Metrics.PanelChrome);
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
                Hide(keepReading: _reader.Content is { } shown && _host.IsReadingAloud(shown.Id));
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
        _host.Changed += UpdateBanner;
    }

    public Window Window => _window;
    public nint WindowHandle => Chrome.Handle(_window);

    public bool IsOpen => _open;

    public void Show()
    {
        CloseSheet();
        ClosePreview();
        CloseReader();
        _page.Close(explicitly: false);
        _query.Text = "";
        _actions.Hide();
        UpdateBanner();
        ShowResults(scrollToSelection: true);
        _height.Snap();
        Chrome.PlaceCentered(_window, Metrics.PanelWidth, _height.Value, Metrics.PanelTopFraction);
        _open = true;
        _shownAt = Environment.TickCount64;
        _lastUnlockSequence = _host.Lock.UnlockSequence;
        ApplyTheme();
        _window.Activate();
        _query.Focus(FocusState.Programmatic);
        _host.Lock.RecordActivity();
        Fade(true, null);
    }

    /// <summary>Hides the panel. With <paramref name="keepReading"/>, an item being read aloud keeps being read; the reader closes when the panel next opens.</summary>
    public void Hide(bool keepReading = false)
    {
        if (!_open)
        {
            return;
        }

        if (!keepReading)
        {
            CloseReader();
        }

        _open = false;
        _page.Close(explicitly: false);
        _saving = null;
        _results.Clear();
        _actions.Hide();
        Fade(false, () => _window.AppWindow.Hide());
        _host.Lock.LockIfImmediate();
    }

    public void Refresh()
    {
        if (!_open || _sheet.Visibility == Visibility.Visible || _reader.IsOpen || _page.IsOpen)
        {
            return;
        }

        var unlockedNow = _host.Lock.UnlockSequence != _lastUnlockSequence;
        _lastUnlockSequence = _host.Lock.UnlockSequence;
        ShowResults(scrollToSelection: false);
        if (unlockedNow && !_host.Lock.IsLocked)
        {
            AppLock.PlayReveal(_results);
        }
    }

    public void BeginSave(Entry entry)
    {
        _saving = entry;
        _sheetName.Text = entry.Title;
        _sheetKeyword.Text = entry.Keyword.TrimStart(';');
        _sheetGroup.Text = _host.GroupOf(entry);
        _sheetError.Visibility = Visibility.Collapsed;
        UpdateSheetHelp();
        _actions.Hide();
        _sheet.Visibility = Visibility.Visible;
        _resultsScroll.Visibility = Visibility.Collapsed;
        _height.MoveTo(Math.Max(_height.Value, Metrics.PanelChrome + SheetHeight));
        _sheetName.Focus(FocusState.Programmatic);
        _sheetName.SelectAll();
    }

    private void ShowResults(bool scrollToSelection)
    {
        var entries = _host.Search(_query.Text);
        var typed = _query.Text.Trim();
        var noClips = typed.Length > 0 && !entries.Any(static entry => entry.Kind is EntryKind.Clip or EntryKind.Calculation || entry.Section == PanelSearch.SectionRecent);
        _results.Set(entries, scrollToSelection, noClips ? $"No clips match “{typed}”." : "");
        var nothing = entries.Count == 0;
        _emptyText.Visibility = nothing ? Visibility.Visible : Visibility.Collapsed;
        _resultsScroll.Visibility = nothing ? Visibility.Collapsed : Visibility.Visible;
        Fit();
    }

    private void Fit()
    {
        if (_sheet.Visibility == Visibility.Visible || _reader.IsOpen || _page.IsOpen)
        {
            return;
        }

        var bannerHeight = _pausedBanner.Visibility == Visibility.Visible ? Metrics.BannerHeight : 0;
        var content = _results.Count == 0 ? EmptyBodyHeight : _results.ContentHeight + Metrics.PanelInset * 2;
        var height = Metrics.PanelChrome + bannerHeight + Math.Min(content, Metrics.MaxPanelHeight - Metrics.PanelChrome - bannerHeight);
        _height.MoveTo(Math.Min(Metrics.MaxPanelHeight, height));
    }

    private void UpdateBanner()
    {
        _pausedBanner.Visibility = _host.Paused ? Visibility.Visible : Visibility.Collapsed;
        if (_open)
        {
            Fit();
        }
    }

    private void OnKey(KeyRoutedEventArgs args)
    {
        _host.Lock.RecordActivity();
        if (_actions.IsOpen && _actions.Handle(args.Key))
        {
            args.Handled = true;
            return;
        }

        var key = args.Key;
        if (_reader.IsOpen)
        {
            args.Handled = true;
            if (key == VirtualKey.Escape)
            {
                CloseReader();
            }
            else
            {
                _reader.Scroll(key);
            }

            return;
        }

        if (_page.IsOpen)
        {
            args.Handled = true;
            if (key == VirtualKey.Escape)
            {
                ClosePage();
            }

            return;
        }

        if (_preview.Visibility == Visibility.Visible)
        {
            OnPreviewKey(args);
            return;
        }

        if (key == VirtualKey.Escape)
        {
            args.Handled = true;
            if (_query.Text.Length > 0)
            {
                _query.Text = "";
            }
            else
            {
                Hide();
            }

            return;
        }

        if (key == VirtualKey.Down)
        {
            args.Handled = true;
            _results.Move(1);
            return;
        }

        if (key == VirtualKey.Up)
        {
            args.Handled = true;
            _results.Move(-1);
            return;
        }

        if (key == VirtualKey.Enter)
        {
            args.Handled = true;
            Invoke(reveal: KeyState.Control(), plain: KeyState.Shift());
            return;
        }

        if (key == VirtualKey.Space && _query.Text.Length == 0 && _results.Current is Entry previewed)
        {
            args.Handled = true;
            OpenPreview(previewed);
            return;
        }

        if (key == VirtualKey.K && KeyState.Control())
        {
            args.Handled = true;
            OpenActions();
            return;
        }

        if (key == VirtualKey.S && KeyState.Control() && _results.Current is Entry saved && _host.CanSave(saved))
        {
            args.Handled = true;
            _host.SaveClipNow(saved);
            return;
        }

        if (key == VirtualKey.C && KeyState.Control() && KeyState.Shift() && _results.Current is Entry located)
        {
            args.Handled = true;
            CopyPath(located);
            return;
        }

        var textFocused = _query.FocusState != FocusState.Unfocused;
        if (key == VirtualKey.Delete && (KeyState.Shift() || (KeyState.Control() && !textFocused)) && _results.Current is Entry doomed)
        {
            args.Handled = true;
            _host.DeleteEntry(doomed);
            return;
        }

        if (key == VirtualKey.Z && KeyState.Control() && _host.HasPendingUndo)
        {
            args.Handled = true;
            _host.Undo();
            return;
        }

        if (KeyState.Control() && Digit(key) is int digit && digit - 1 < _results.Count)
        {
            args.Handled = true;
            _results.Select(digit - 1);
            Invoke(reveal: false, plain: false);
        }
    }

    private void OnPreviewKey(KeyRoutedEventArgs args)
    {
        args.Handled = true;
        if (args.Key is VirtualKey.Escape or VirtualKey.Space)
        {
            ClosePreview();
        }
        else if (args.Key == VirtualKey.Enter)
        {
            Invoke(reveal: false, plain: KeyState.Shift());
        }
    }

    private void OpenActions()
    {
        if (_results.Current is not Entry entry || _results.CurrentElement is not FrameworkElement anchor)
        {
            return;
        }

        _actions.Show(anchor, _host.Actions(entry, () => BeginSave(entry)));
    }

    private void Invoke(bool reveal, bool plain)
    {
        if (_results.Current is not Entry entry)
        {
            return;
        }

        if (entry.Kind == EntryKind.Saved && !reveal)
        {
            _ = ReadAsync(entry, explicitRead: false);
            return;
        }

        _host.Activate(entry, reveal, plain);
    }

    /// <summary>Opens a saved page, meeting or PDF in the reader, and anything else the way Enter opens it.</summary>
    private async Task ReadAsync(Entry entry, bool explicitRead)
    {
        var content = await _host.ReaderFor(entry, explicitRead);
        if (!_open || _sheet.Visibility == Visibility.Visible)
        {
            return;
        }

        if (content is null)
        {
            _host.Activate(entry, false, false);
            return;
        }

        ClosePreview();
        _actions.Hide();
        _resultsScroll.Visibility = Visibility.Collapsed;
        _reader.Open(content);
        _height.MoveTo(Metrics.MaxPanelHeight);
    }

    private void CloseReader()
    {
        if (_reader.Close() is not { } position)
        {
            return;
        }

        if (!_host.StopReadAloud(position.Id))
        {
            _host.SetReadIndex(position.Id, position.Index);
        }

        _resultsScroll.Visibility = _results.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        Fit();
        _query.Focus(FocusState.Programmatic);
    }

    public void ShowPage(PanelPageContent content)
    {
        if (!_open)
        {
            Show();
        }

        CloseSheet();
        ClosePreview();
        CloseReader();
        _actions.Hide();
        _resultsScroll.Visibility = Visibility.Collapsed;
        _page.Open(content);
        _height.MoveTo(Metrics.MaxPanelHeight);
    }

    public void EndPage(UIElement body)
    {
        if (_page.Shows(body))
        {
            ClosePage();
        }
    }

    private void ClosePage()
    {
        if (!_page.Close(explicitly: true))
        {
            return;
        }

        ShowResults(scrollToSelection: false);
        _query.Focus(FocusState.Programmatic);
    }

    private void CopyNotes(string notes)
    {
        _host.CopyText(notes, false);
        _host.ShowHud("Notes copied.", undo: false);
    }

    private void CopyPath(Entry entry)
    {
        var path = entry.Kind == EntryKind.File ? entry.Payload : entry.IconPath;
        if (path.Length > 0)
        {
            _host.CopyText(path, false);
            _host.ShowHud("Path copied.", undo: false);
        }
    }

    private void OpenPreview(Entry entry)
    {
        var text = _host.PreviewText(entry);
        if (text.Length == 0)
        {
            return;
        }

        _previewTitle.Text = entry.Title;
        _previewVerb.Text = entry.Kind == EntryKind.Saved ? "Open" : "Paste";
        _previewText.Text = text;
        _resultsScroll.Visibility = Visibility.Collapsed;
        _preview.Visibility = Visibility.Visible;
        _height.MoveTo(Math.Max(_height.Value, Metrics.PanelChrome + SheetHeight));
    }

    private void ClosePreview()
    {
        if (_preview.Visibility != Visibility.Visible)
        {
            return;
        }

        _preview.Visibility = Visibility.Collapsed;
        _resultsScroll.Visibility = _results.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        Fit();
    }

    private void CloseSheet()
    {
        if (_sheet.Visibility != Visibility.Visible)
        {
            return;
        }

        _saving = null;
        _sheet.Visibility = Visibility.Collapsed;
        _resultsScroll.Visibility = _results.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        Fit();
        _query.Focus(FocusState.Programmatic);
    }

    private void CommitSheet()
    {
        if (_saving is null)
        {
            return;
        }

        var error = _host.EditSaved(_saving, _sheetName.Text, _sheetKeyword.Text, _sheetGroup.Text);
        if (error is not null)
        {
            _sheetError.Text = error;
            _sheetError.Visibility = Visibility.Visible;
            return;
        }

        CloseSheet();
        ShowResults(scrollToSelection: false);
    }

    private void UpdateSheetHelp()
    {
        var keyword = _sheetKeyword.Text.Trim().TrimStart(';');
        _sheetHelp.Text = keyword.Length == 0 ? "" : $"Type ;{keyword} in any app to paste it.";
        _sheetHelp.Visibility = keyword.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private Grid BuildSheet()
    {
        _sheetName.Header = "Name";
        _sheetName.FontFamily = Theme.Sans;
        _sheetName.FontSize = TypeScale.Body;
        Widgets.Boxed(_sheetName);
        AutomationProperties.SetName(_sheetName, "Name");
        _sheetKeyword.Header = "Keyword";
        _sheetKeyword.PlaceholderText = ";addr";
        _sheetKeyword.FontFamily = Theme.Mono;
        _sheetKeyword.FontSize = TypeScale.Body;
        Widgets.Boxed(_sheetKeyword);
        AutomationProperties.SetName(_sheetKeyword, "Keyword");
        _sheetGroup.Header = "Group";
        _sheetGroup.FontFamily = Theme.Sans;
        _sheetGroup.FontSize = TypeScale.Body;
        Widgets.Boxed(_sheetGroup);
        AutomationProperties.SetName(_sheetGroup, "Group");
        _sheetKeyword.TextChanged += (_, _) =>
        {
            _sheetError.Visibility = Visibility.Collapsed;
            UpdateSheetHelp();
        };

        var cancel = Widgets.Quiet("Cancel");
        AutomationProperties.SetName(cancel, "Cancel");
        cancel.Click += (_, _) => CloseSheet();
        var save = Widgets.Primary("Save");
        AutomationProperties.SetName(save, "Save");
        save.Click += (_, _) => CommitSheet();
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Md, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(cancel);
        buttons.Children.Add(save);

        var form = new StackPanel { Width = SheetWidth, Spacing = Space.Lg, VerticalAlignment = VerticalAlignment.Center };
        form.Children.Add(_sheetTitle);
        form.Children.Add(_sheetName);
        form.Children.Add(_sheetKeyword);
        form.Children.Add(_sheetGroup);
        form.Children.Add(_sheetHelp);
        form.Children.Add(_sheetError);
        form.Children.Add(buttons);
        form.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                CloseSheet();
            }
            else if (args.Key == VirtualKey.Enter && args.OriginalSource is not Button)
            {
                args.Handled = true;
                CommitSheet();
            }
        };
        var host = new Grid { Background = Theme.Card };
        host.Children.Add(form);
        return host;
    }

    private Border BuildPreview()
    {
        var hint = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Xs, HorizontalAlignment = HorizontalAlignment.Right };
        hint.Children.Add(_previewVerb);
        hint.Children.Add(Widgets.EnterKey(onHighlight: false));
        var scroll = new ScrollViewer { Content = _previewText, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var layout = new Grid { Padding = new Thickness(Space.Xl) };
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.Children.Add(_previewTitle);
        Grid.SetRow(scroll, 1);
        scroll.Margin = new Thickness(0, Space.Md, 0, Space.Md);
        layout.Children.Add(scroll);
        Grid.SetRow(hint, 2);
        layout.Children.Add(hint);
        return new Border { Background = Theme.Card, Child = layout };
    }

    private Border PausedBanner()
    {
        var icon = new TextBlock
        {
            Text = PauseGlyph,
            FontFamily = Theme.Icons,
            FontSize = TypeScale.Body,
            Foreground = Theme.Secondary,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var text = Widgets.Text("Paused. New copies are not kept.", TypeScale.Small);
        text.Margin = new Thickness(Space.Md, 0, Space.Lg, 0);
        var resume = Widgets.Quiet("Resume");
        AutomationProperties.SetName(resume, "Resume");
        resume.Click += (_, _) => _host.TogglePause();
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(Space.Xl, 0, Space.Xl, 0) };
        row.Children.Add(icon);
        row.Children.Add(text);
        row.Children.Add(resume);
        return new Border
        {
            Height = Metrics.BannerHeight - Space.Xs,
            Margin = new Thickness(0, Space.Xs, 0, 0),
            CornerRadius = new CornerRadius(Radius.Inset),
            Background = Theme.Fill,
            Child = row,
            Visibility = Visibility.Collapsed,
        };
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
}
