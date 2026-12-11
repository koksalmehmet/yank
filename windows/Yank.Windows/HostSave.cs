// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Streams;
using Yank.Core;

namespace Yank.Windows;

/// <summary>The save key: what is selected in the window in front goes into the library, as a note, a link or files.</summary>
internal sealed partial class Host
{
    private const int HotkeySaveToLibrary = 11;
    private const int CopyWaitMilliseconds = 600;
    private const int CopyPollMilliseconds = 25;
    private const int ClipboardSettleMilliseconds = 60;
    private const string ImageFileName = "Image ";
    private const string ImageStampFormat = "yyyy-MM-dd HH.mm.ss";
    private const string PngExtension = ".png";
    private const string PngMime = "image/png";

    /// <summary>Programs where Ctrl+C stops what is running, so Yank never presses it there. Terminals inside other programs are found by <see cref="UiAutomation.FocusIsTerminal"/>.</summary>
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

    /// <summary>What the clipboard held before Yank copied the selection. Disposing it puts that back, and the change is not recorded as a clip.</summary>
    private sealed class SelectionCopy(Host host, DataPackageView? content, DataPackage? before) : IDisposable
    {
        /// <summary>What was copied, or null when nothing was selected and the caller asked not to be told.</summary>
        public DataPackageView? Content { get; } = content;

        public void Dispose() => host.RestoreClipboard(before);
    }

    /// <summary>
    /// Copies what is selected in the window by pressing Ctrl+C there, and returns what landed on the clipboard. Returns null, after
    /// saying why, when nothing was copied. Consoles are left alone, because Ctrl+C stops what is running in them, and so is a
    /// clipboard that Yank could not put back. The clipboard is put back as it was when the returned copy is disposed, and neither
    /// change is kept as a clip. With <paramref name="reportEmpty"/>
    /// off, a selection that is empty comes back as a copy with no content instead of a message.
    /// </summary>
    private async Task<SelectionCopy?> CopySelectionAsync(nint target, bool reportEmpty = true)
    {
        if (ConsoleProgram.Contains(Path.GetFileNameWithoutExtension(Native.ExecutableOf(target))) || await Task.Run(() => UiAutomation.FocusIsTerminal()))
        {
            ShowHud("Select it in another window first.", undo: false);
            return null;
        }

        Native.ReleaseModifiers();
        var previous = await SnapshotClipboardAsync();
        if (previous is null)
        {
            ShowHud("Your clipboard holds something Yank can’t put back, so it left it alone.", undo: false);
            return null;
        }

        var before = Native.ClipboardSequence();
        _suppressUntil = Environment.TickCount64 + CopyWaitMilliseconds + ClipboardSettleMilliseconds + Metrics.ClipboardSuppressMilliseconds;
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
                if (reportEmpty)
                {
                    ShowHud("Nothing is selected.", undo: false);
                    return null;
                }

                return new SelectionCopy(this, null, null);
            }

            await Task.Delay(CopyPollMilliseconds);
        }

        await Task.Delay(ClipboardSettleMilliseconds);
        return new SelectionCopy(this, Clipboard.GetContent(), previous);
    }

    /// <summary>
    /// Reads the clipboard into a copy that does not depend on the program that put it there. Null when it holds something Yank cannot
    /// carry (so it is left alone), and a package with nothing in it when the clipboard was empty.
    /// </summary>
    private static async Task<DataPackage?> SnapshotClipboardAsync()
    {
        try
        {
            var view = Clipboard.GetContent();
            var package = new DataPackage();
            var carried = false;
            if (view.Contains(StandardDataFormats.StorageItems))
            {
                package.SetStorageItems(await view.GetStorageItemsAsync());
                carried = true;
            }

            if (view.Contains(StandardDataFormats.Text))
            {
                package.SetText(await view.GetTextAsync());
                carried = true;
            }

            if (view.Contains(StandardDataFormats.Html))
            {
                package.SetHtmlFormat(await view.GetHtmlFormatAsync());
                carried = true;
            }

            if (view.Contains(StandardDataFormats.Rtf))
            {
                package.SetRtf(await view.GetRtfAsync());
                carried = true;
            }

            if (view.Contains(StandardDataFormats.Bitmap))
            {
                var picture = new InMemoryRandomAccessStream();
                using (var source = await (await view.GetBitmapAsync()).OpenReadAsync())
                {
                    await RandomAccessStream.CopyAsync(source, picture);
                }

                picture.Seek(0);
                package.SetBitmap(RandomAccessStreamReference.CreateFromStream(picture));
                carried = true;
            }

            return carried || view.AvailableFormats.Count == 0 ? package : null;
        }
        catch (Exception ex) when (ex is COMException or InvalidOperationException or UnauthorizedAccessException)
        {
            Log.Write("Clipboard", ex);
            return null;
        }
    }

    /// <summary>Puts the clipboard back as <see cref="SnapshotClipboardAsync"/> read it, without Yank keeping that as a clip.</summary>
    private void RestoreClipboard(DataPackage? before)
    {
        if (before is null)
        {
            return;
        }

        Suppress();
        try
        {
            if (before.GetView().AvailableFormats.Count == 0)
            {
                Clipboard.Clear();
            }
            else
            {
                Clipboard.SetContent(before);
                Clipboard.Flush();
            }
        }
        catch (Exception ex) when (ex is COMException or InvalidOperationException or UnauthorizedAccessException)
        {
            Log.Write("Clipboard", ex);
        }
    }

    private async Task SaveSelectionAsync(nint target)
    {
        try
        {
            var inBrowser = BrowserPage.IsBrowser(target);
            if (await CopySelectionAsync(target, reportEmpty: !inBrowser) is not { } copy)
            {
                return;
            }

            using var restoreWhenDone = copy;
            if (copy.Content is not { } content)
            {
                await SaveBrowserPageAsync(target);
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

    /// <summary>With nothing selected in a browser, the page it shows is kept: its address and title, which the browser's window gives.</summary>
    private async Task SaveBrowserPageAsync(nint target)
    {
        if (await BrowserPage.ReadAsync(target) is not { } page)
        {
            ShowHud("Nothing is selected.", undo: false);
            return;
        }

        if (SavedItems.All().Any(item => item.Kind == SavedRecord.KindPage && string.Equals(item.Address, page.Address, StringComparison.Ordinal)))
        {
            ShowHud("Already saved", undo: false);
            return;
        }

        _hud.ShowStatus("Saving the page…");
        var readable = await PageFetcher.FetchAsync(page.Address, CancellationToken.None);
        var title = page.Title == page.Address && readable?.Title is { Length: > 0 } fetched ? fetched : page.Title;
        var record = SavedItems.SavePage(page.Address, title, readable?.Text ?? "");
        ArmUndo("Saved “" + ShortTitle(record.DisplayName) + "”", UndoScope.Snippet, () =>
        {
            SavedItems.Delete(record.Id);
            AfterLocalChange();
        });
        AfterLocalChange();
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

    public void SaveClipNow(Entry entry)
    {
        if (!RequireUnlocked("Unlock Yank to save your clips."))
        {
            return;
        }

        var clip = Database.FindClip(entry.Payload);
        if (clip is null || clip.Deleted)
        {
            ShowHud("That clip is gone.", undo: false);
            return;
        }

        _ = SaveClipAsync(clip);
    }

    private async Task SaveClipAsync(ClipRecord clip)
    {
        try
        {
            switch (clip.Kind)
            {
                case "text" or "link":
                    SaveSelectedText(clip.FullText);
                    break;
                case "image" when clip.Image is { Length: > 0 } picture:
                    await SaveImageAsync(picture);
                    break;
                case "files":
                    await SaveFilesAsync(clip.Body.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries));
                    break;
                default:
                    ShowHud("This clip cannot be saved.", undo: false);
                    break;
            }
        }
        catch (Exception ex)
        {
            Log.Write("Save", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private async Task SaveImageAsync(byte[] png)
    {
        var name = ImageFileName + DateTime.Now.ToString(ImageStampFormat, System.Globalization.CultureInfo.InvariantCulture) + PngExtension;
        var saved = await Task.Run(() =>
        {
            using var source = new MemoryStream(png, writable: false);
            return SavedItems.SaveContent(source, name, PngMime, SavedRecord.OriginSave, kept: true);
        });
        ArmUndo("Saved “" + ShortTitle(saved.DisplayName) + "”", UndoScope.Snippet, () =>
        {
            SavedItems.Delete(saved.Id);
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
