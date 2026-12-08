// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Windows.ApplicationModel.DataTransfer;

namespace Yank.Windows;

/// <summary>Reading a saved page or the selected text aloud. A page remembers the sentence it reached, so it carries on from there.</summary>
internal sealed partial class Host
{
    private const int SaveReadIndexEvery = 5;

    private CancellationTokenSource? _readCancel;
    private string _readingId = "";

    /// <summary>Told when reading starts or stops, so the reader can show Read aloud or Stop.</summary>
    public event Action? ReadingChanged;

    public bool IsReadingAloud(string id) => _readCancel is not null && _readingId == id;

    /// <summary>Reads the item aloud from the sentence in <paramref name="content"/>, or stops when it is already being read.</summary>
    public void ToggleReadAloud(ReaderContent content)
    {
        if (IsReadingAloud(content.Id))
        {
            StopReadAloud();
            return;
        }

        StopReadAloud();
        _ = ReadAloudAsync(content.Id, content.Paragraphs, content.StartIndex);
    }

    /// <summary>Stops reading. Returns whether the item was being read, in which case its place is saved as reading ends.</summary>
    public bool StopReadAloud(string id)
    {
        if (!IsReadingAloud(id))
        {
            return false;
        }

        StopReadAloud();
        return true;
    }

    private void StopReadAloud() => _readCancel?.Cancel();

    private async Task ReadAloudAsync(string id, IReadOnlyList<string> paragraphs, int start)
    {
        var sentences = paragraphs.SelectMany(static paragraph => ReaderText.Sentences(paragraph)).ToArray();
        if (sentences.Length == 0)
        {
            return;
        }

        var reached = start < sentences.Length ? Math.Max(start, 0) : 0;
        using var cancel = new CancellationTokenSource();
        _readCancel = cancel;
        _readingId = id;
        ReadingChanged?.Invoke();
        try
        {
            await ReadAloud.ReadAsync(sentences, reached, index =>
            {
                reached = index;
                if (id.Length > 0 && index % SaveReadIndexEvery == 0)
                {
                    SetReadIndex(id, index);
                }
            }, cancel.Token);
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex) when (ex is InvalidOperationException or COMException)
        {
            Log.Write("ReadAloud", ex);
            ShowHud("Yank couldn’t read that aloud.", undo: false);
        }
        finally
        {
            if (ReferenceEquals(_readCancel, cancel))
            {
                _readCancel = null;
                _readingId = "";
            }

            if (id.Length > 0)
            {
                SetReadIndex(id, reached);
            }

            ReadingChanged?.Invoke();
        }
    }

    /// <summary>The "readAloud" command: reads what is selected in the window in front, or stops when something is being read.</summary>
    private void ReadSelectionAloud()
    {
        if (_readCancel is not null)
        {
            StopReadAloud();
            return;
        }

        RememberForeground();
        var target = _pasteTarget;
        HidePanels();
        _ = ReadSelectionAsync(target);
    }

    private async Task ReadSelectionAsync(nint target)
    {
        try
        {
            if (await CopySelectionAsync(target) is not { } copy)
            {
                return;
            }

            string raw;
            using (copy)
            {
                if (copy.Content is not { } content || !content.Contains(StandardDataFormats.Text))
                {
                    return;
                }

                raw = await content.GetTextAsync();
            }

            var text = ReaderText.Paragraphs(raw);
            if (text.Count == 0)
            {
                ShowHud("Nothing is selected.", undo: false);
                return;
            }

            await ReadAloudAsync("", text, 0);
        }
        catch (Exception ex)
        {
            Log.Write("ReadAloud", ex);
            ShowHud(ex.Message, undo: false);
        }
    }
}
