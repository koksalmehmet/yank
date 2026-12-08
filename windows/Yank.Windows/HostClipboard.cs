// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Windows.ApplicationModel.DataTransfer;

namespace Yank.Windows;

/// <summary>The clipboard extras: clearing it after a time, pasting plain text and cleaning links.</summary>
internal sealed partial class Host
{
    private const int HotkeyPastePlain = 10;
    private const int EmptyClipboardSoonSeconds = 60;

    private SyncedSettings? _synced;
    private DispatcherTimer? _clearTimer;
    private uint _clearSequence;
    private uint _clearedSequence;

    public static IReadOnlyList<int> AutoClearChoices { get; } = [0, 30, 60, 300];

    /// <summary>The settings that sync as fields of their own.</summary>
    private SyncedSettings Synced => _synced ??= new SyncedSettings(Database);

    /// <summary>How long after a copy the clipboard is emptied; zero leaves it alone.</summary>
    public int AutoClearSeconds => Synced.AutoClearSeconds;

    public bool CleanLinks => Synced.CleanLinks;

    public void SetAutoClearSeconds(int seconds)
    {
        Synced.SetAutoClearSeconds(Math.Clamp(seconds, 0, SyncedSettings.MaxAutoClearSeconds), NowMillis());
        if (seconds <= 0)
        {
            _clearTimer?.Stop();
        }

        AfterLocalChange();
    }

    public void SetCleanLinks(bool enabled)
    {
        Synced.SetCleanLinks(enabled, NowMillis());
        AfterLocalChange();
    }

    /// <summary>Starts the countdown to emptying whatever the clipboard holds now. A later copy restarts it.</summary>
    private void ArmClipboardClear(int seconds)
    {
        var sequence = Native.ClipboardSequence();
        if (seconds <= 0 || sequence == _clearedSequence)
        {
            return;
        }

        _clearSequence = sequence;
        if (_clearTimer is null)
        {
            var timer = new DispatcherTimer();
            timer.Tick += (_, _) =>
            {
                timer.Stop();
                ClearClipboardIfUnchanged();
            };
            _clearTimer = timer;
        }

        _clearTimer.Stop();
        _clearTimer.Interval = TimeSpan.FromSeconds(seconds);
        _clearTimer.Start();
    }

    private void ClearClipboardIfUnchanged()
    {
        if (Native.ClipboardSequence() != _clearSequence)
        {
            return;
        }

        try
        {
            Suppress();
            Native.ClearClipboard(_hook.Handle);
            _clearedSequence = Native.ClipboardSequence();
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
        }
    }

    private void EmptyClipboardSoon()
    {
        ArmClipboardClear(EmptyClipboardSoonSeconds);
        ShowHud("The clipboard empties in 1 minute", undo: false);
    }

    /// <summary>Copies the clean address of a link just captured; the original stays in history.</summary>
    private void CleanCopiedLink(string text, uint sequence)
    {
        if (!CleanLinks || Native.ClipboardSequence() != sequence || LinkCleaner.Clean(text) is not { } clean)
        {
            return;
        }

        try
        {
            Suppress();
            Native.SetClipboardText(_hook.Handle, clean, excludeFromHistory: false);
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void CleanLinkOnClipboard()
    {
        HidePanels();
        _ = CleanLinkOnClipboardAsync();
    }

    private async Task CleanLinkOnClipboardAsync()
    {
        try
        {
            var content = Clipboard.GetContent();
            var text = content.Contains(StandardDataFormats.Text) ? await content.GetTextAsync() : "";
            if (LinkCleaner.Clean(text) is not { } clean)
            {
                ShowHud("There is no link to clean", undo: false);
                return;
            }

            Suppress();
            Native.SetClipboardText(_hook.Handle, clean, excludeFromHistory: false);
            ShowHud("Link cleaned", undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("Clipboard", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void PastePlainText()
    {
        RememberForeground();
        HidePanels();
        _ = PastePlainTextAsync(_pasteTarget);
    }

    private async Task PastePlainTextAsync(nint target)
    {
        try
        {
            var content = Clipboard.GetContent();
            if (!content.Contains(StandardDataFormats.Text))
            {
                ShowHud("There is no text to paste", undo: false);
                return;
            }

            var text = await content.GetTextAsync();
            Suppress();
            Native.SetClipboardText(_hook.Handle, text, excludeFromHistory: false);
            Native.ReleaseModifiers();
            if (!Native.PasteKeystroke(target))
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
}
