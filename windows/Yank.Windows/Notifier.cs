// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using Windows.UI.StartScreen;

namespace Yank.Windows;

internal sealed class ToastAction
{
    public required string Title { get; init; }
    public required string Id { get; init; }
}

internal sealed class Notifier
{
    private const int JumpListClips = 7;
    private const int ToastGap = 16;
    private readonly Host _host;
    private readonly DispatcherQueue _queue;
    private readonly Window _fallback = new() { Title = "Yank" };
    private readonly TextBlock _title;
    private readonly StackPanel _buttons = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
    private readonly DispatcherTimer _hide = new() { Interval = TimeSpan.FromMilliseconds(Metrics.HudMilliseconds) };
    private readonly SemaphoreSlim _jumpSave = new(1, 1);
    private int _jumpGeneration;
    private bool _platformReady;
    private bool _jumpLogged;

    public Notifier(Host host, DispatcherQueue queue)
    {
        _host = host;
        _queue = queue;
        Chrome.Prepare(_fallback, WindowRole.Toast);
        _title = Widgets.Text("", 14, semibold: true);
        var root = new StackPanel { Padding = new Thickness(16), Spacing = 12 };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(Widgets.Brand(16));
        header.Children.Add(Widgets.Text("Yank", 12, secondary: true));
        root.Children.Add(header);
        root.Children.Add(_title);
        root.Children.Add(_buttons);
        _fallback.Content = new Border
        {
            Background = Theme.Transparent,
            Child = root,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
        };
        _hide.Tick += (_, _) => _fallback.AppWindow.Hide();
        _fallback.AppWindow.Closing += (_, args) => args.Cancel = true;
        try
        {
            AppNotificationManager.Default.NotificationInvoked += (_, args) =>
            {
                var id = args.Arguments.TryGetValue("action", out var value) ? value : "";
                _queue.TryEnqueue(() => _host.OnToast(id));
            };
            AppNotificationManager.Default.Register();
            _platformReady = true;
        }
        catch (Exception ex)
        {
            Log.Write("Toast", ex);
        }
    }

    public void Show(string title, IReadOnlyList<ToastAction> actions)
    {
        if (_platformReady && TryPlatform(title, actions))
        {
            return;
        }

        ShowFallback(title, actions);
    }

    public void UpdateJumpList(IReadOnlyList<ClipSummary> clips, bool paused)
    {
        var generation = Interlocked.Increment(ref _jumpGeneration);
        _ = UpdateJumpListAsync(clips, paused, generation);
    }

    private bool TryPlatform(string title, IReadOnlyList<ToastAction> actions)
    {
        try
        {
            var builder = new AppNotificationBuilder().AddText(title);
            foreach (var action in actions)
            {
                builder.AddButton(new AppNotificationButton(action.Title).AddArgument("action", action.Id));
            }

            AppNotificationManager.Default.Show(builder.BuildNotification());
            return true;
        }
        catch (Exception ex)
        {
            Log.Write("Toast", ex);
            _platformReady = false;
            return false;
        }
    }

    private void ShowFallback(string title, IReadOnlyList<ToastAction> actions)
    {
        _title.Text = title;
        _buttons.Children.Clear();
        foreach (var action in actions)
        {
            var button = new Button
            {
                Content = Widgets.Text(action.Title, 14),
                Height = 32,
                MinWidth = 120,
                CornerRadius = new CornerRadius(Metrics.Corner),
                BorderBrush = Theme.Rule,
                BorderThickness = new Thickness(1),
                Background = Theme.KeyFill,
            };
            var id = action.Id;
            button.Click += (_, _) =>
            {
                _fallback.AppWindow.Hide();
                _host.OnToast(id);
            };
            _buttons.Children.Add(button);
        }

        _buttons.Visibility = actions.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (_fallback.Content is FrameworkElement root)
        {
            root.RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        }

        Native.GetCursorPos(out var cursor);
        var area = Native.WorkAreaAt(cursor.X, cursor.Y);
        var width = Native.DipToPx(Metrics.ToastWidth, area.Dpi);
        var height = Native.DipToPx(actions.Count == 0 ? 88 : 132, area.Dpi);
        var left = area.Right - width - Native.DipToPx(ToastGap, area.Dpi);
        var top = area.Bottom - height - Native.DipToPx(ToastGap, area.Dpi);
        _fallback.AppWindow.MoveAndResize(new global::Windows.Graphics.RectInt32(left, top, width, height));
        _fallback.Activate();
        _hide.Stop();
        if (actions.Count == 0)
        {
            _hide.Start();
        }
    }

    private async Task UpdateJumpListAsync(IReadOnlyList<ClipSummary> clips, bool paused, int generation)
    {
        var acquired = false;
        try
        {
            // Saves are serialized and a stale generation is dropped so a refresh that started
            // while Yank was unlocked cannot write clip titles over the list App Lock cleared.
            await _jumpSave.WaitAsync();
            acquired = true;
            if (generation != Volatile.Read(ref _jumpGeneration))
            {
                return;
            }

            var list = await JumpList.LoadCurrentAsync();
            if (generation != Volatile.Read(ref _jumpGeneration))
            {
                return;
            }

            list.SystemGroupKind = JumpListSystemGroupKind.None;
            list.Items.Clear();
            foreach (var clip in clips.Take(JumpListClips))
            {
                var title = string.IsNullOrWhiteSpace(clip.Title) ? clip.Body : clip.Title;
                if (title.Length > Metrics.TitleLimit)
                {
                    title = title[..Metrics.TitleLimit];
                }

                var item = JumpListItem.CreateWithArguments("clip:" + clip.Id, title.Length == 0 ? "Clip" : title);
                item.GroupName = "Recent clips";
                list.Items.Add(item);
            }

            var pause = JumpListItem.CreateWithArguments("pause", paused ? "Resume" : "Pause capture");
            pause.GroupName = "Pause capture";
            list.Items.Add(pause);
            if (generation != Volatile.Read(ref _jumpGeneration))
            {
                return;
            }

            await list.SaveAsync();
        }
        catch (Exception ex)
        {
            if (!_jumpLogged)
            {
                _jumpLogged = true;
                Log.Write("JumpList", ex);
            }
        }
        finally
        {
            if (acquired)
            {
                _jumpSave.Release();
            }
        }
    }
}
