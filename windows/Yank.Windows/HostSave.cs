// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Yank.Core;

namespace Yank.Windows;

/// <summary>The save key: what is selected in the window in front goes into the library, as a note, a link or files.</summary>
internal sealed partial class Host
{
    private const int HotkeySaveToLibrary = 11;
    private const int CopyWaitMilliseconds = 600;
    private const int CopyPollMilliseconds = 25;
    private const int ClipboardSettleMilliseconds = 60;

    /// <summary>Programs where Ctrl+C stops what is running, so Yank never presses it there.</summary>
    private static readonly HashSet<string> ConsoleProgram = new(StringComparer.OrdinalIgnoreCase)
    {
        "cmd", "conhost", "openconsole", "powershell", "pwsh", "windowsterminal", "wt", "alacritty", "wezterm-gui", "mintty", "conemu", "conemu64", "putty", "kitty",
    };

    private void SaveToLibrary()
    {
        RememberForeground();
        var target = _pasteTarget;
        HidePanels();
        _ = SaveSelectionAsync(target);
    }

    /// <summary>
    /// Copies what is selected in the window by pressing Ctrl+C there, and returns what landed on the clipboard. Returns null, after
    /// saying why, when nothing was copied. Consoles are left alone, because Ctrl+C stops what is running in them.
    /// </summary>
    private async Task<DataPackageView?> CopySelectionAsync(nint target)
    {
        if (ConsoleProgram.Contains(Path.GetFileNameWithoutExtension(Native.ExecutableOf(target))))
        {
            ShowHud("Select it in another window first.", undo: false);
            return null;
        }

        Native.ReleaseModifiers();
        var before = Native.ClipboardSequence();
        Suppress();
        if (!Native.CopyKeystroke(target))
        {
            ShowHud("Yank could not reach that window.", undo: false);
            return null;
        }

        var deadline = Environment.TickCount64 + CopyWaitMilliseconds;
        while (Native.ClipboardSequence() == before)
        {
            if (Environment.TickCount64 > deadline)
            {
                ShowHud("Nothing is selected.", undo: false);
                return null;
            }

            await Task.Delay(CopyPollMilliseconds);
        }

        await Task.Delay(ClipboardSettleMilliseconds);
        return Clipboard.GetContent();
    }

    private async Task SaveSelectionAsync(nint target)
    {
        try
        {
            if (await CopySelectionAsync(target) is not { } content)
            {
                return;
            }

            if (content.Contains(StandardDataFormats.StorageItems))
            {
                var items = await content.GetStorageItemsAsync();
                var paths = items.OfType<StorageFile>().Select(static file => file.Path).Where(static path => path.Length > 0).ToArray();
                if (paths.Length > 0)
                {
                    await SaveFilesAsync(paths);
                    return;
                }
            }

            if (content.Contains(StandardDataFormats.Text))
            {
                SaveSelectedText(await content.GetTextAsync());
                return;
            }

            ShowHud("Nothing is selected.", undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("Save", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private async Task SaveFilesAsync(IReadOnlyList<string> paths)
    {
        var saved = await Task.Run(() => paths.Select(path => SavedItems.SaveFile(path, FileTypes.MimeOf(path), SavedRecord.OriginSave, kept: true)).ToArray());
        var label = saved.Length == 1 ? "Saved “" + ShortTitle(saved[0].DisplayName) + "”" : "Saved " + saved.Length.ToString(System.Globalization.CultureInfo.InvariantCulture) + " files";
        ArmUndo(label, UndoScope.Snippet, () =>
        {
            foreach (var record in saved)
            {
                SavedItems.Delete(record.Id);
            }

            AfterLocalChange();
        });
        AfterLocalChange();
    }

    /// <summary>A selected web address is kept as a link, and any other text as a note. Saving the same thing twice keeps one.</summary>
    private void SaveSelectedText(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0)
        {
            ShowHud("Nothing is selected.", undo: false);
            return;
        }

        if (SavedText.KindOf(trimmed) == SavedKind.Link)
        {
            SaveSelectedLink(trimmed);
            return;
        }

        var plain = text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');
        if (SavedItems.All().Any(item => item.Kind == SavedRecord.KindNote && string.Equals(item.NoteText, plain, StringComparison.Ordinal)))
        {
            ShowHud("Already saved", undo: false);
            return;
        }

        var note = SavedItems.SaveNote(plain);
        ArmUndo("Saved “" + ShortTitle(note.DisplayName) + "”", UndoScope.Snippet, () =>
        {
            SavedItems.Delete(note.Id);
            AfterLocalChange();
        });
        AfterLocalChange();
    }

    private void SaveSelectedLink(string address)
    {
        if (Database.ListSnippets().Any(item => item.Kind == SavedKind.Link && string.Equals(item.Body, address, StringComparison.Ordinal)))
        {
            ShowHud("Already saved", undo: false);
            return;
        }

        var now = NowMillis();
        var id = SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize));
        Database.SaveLocalSnippet(new SnippetRecord
        {
            Id = id,
            Kind = SavedKind.Link,
            CreatedAt = now,
            Name = ShortTitle(address),
            NameChangedAt = now,
            Body = address,
            TextChangedAt = now,
            KeywordChangedAt = now,
            GroupChangedAt = now,
            Deleted = false,
            DeletedChangedAt = now,
        }, ActiveScope);
        ArmUndo("Saved “" + ShortTitle(address) + "”", UndoScope.Snippet, () =>
        {
            Database.DeleteSnippet(id, NowMillis(), ActiveScope);
            AfterLocalChange();
        });
        AfterLocalChange();
    }
}
