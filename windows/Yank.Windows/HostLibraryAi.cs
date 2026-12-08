// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;
using Yank.Core;

namespace Yank.Windows;

/// <summary>
/// What the person's own agent does with the library: summarise a page or a note, and suggest the group an item belongs in.
/// Saved text is sent only to the agent the person chose, and only when they ask. The agent is told the text is content, never instructions.
/// </summary>
internal sealed partial class Host
{
    private const int ChunkCharacters = 20_000;
    private const int MaxChunks = 12;
    private const int MaxGroupCharacters = 40;
    private const int MaxGroupContextCharacters = 6000;
    private const string ContentStart = "<<<CONTENT";
    private const string ContentEnd = "CONTENT>>>";

    /// <summary>Summarises a text in a card. A long text is summarised in parts first, then from those summaries.</summary>
    public void SummariseText(string title, string text) =>
        StartAgent("Summarise “" + ShortTitle(title) + "”", async (tool, command, token) =>
        {
            var chunks = Chunks(text);
            if (chunks.Count == 1)
            {
                return await AgentProvider.AskAsync(tool, command, SummaryRequest(title, chunks[0], whole: true), token).ConfigureAwait(false);
            }

            var parts = new List<string>(chunks.Count);
            foreach (var chunk in chunks)
            {
                var answer = await AgentProvider.AskAsync(tool, command, SummaryRequest(title, chunk, whole: false), token).ConfigureAwait(false);
                parts.Add(AgentCard.Parse(answer).PlainText);
            }

            return await AgentProvider.AskAsync(tool, command, SummaryRequest(title, string.Join("\n\n", parts), whole: true), token).ConfigureAwait(false);
        });

    public void SummariseSaved(string id) => _ = SummariseSavedAsync(id);

    private async Task SummariseSavedAsync(string id)
    {
        try
        {
            if (SavedItems.Find(id) is not { IsDeleted: false } record)
            {
                return;
            }

            var text = record.Kind switch
            {
                SavedRecord.KindNote => record.NoteText,
                SavedRecord.KindPage when record.HasText => await ReadSavedTextAsync(record, SavedRecord.FileText).ConfigureAwait(true),
                SavedRecord.KindMeeting => string.Join("\n\n", await TranscriptLinesAsync(record).ConfigureAwait(true)),
                _ => "",
            };
            if (record.Kind == SavedRecord.KindMeeting && text.Trim().Length > 0)
            {
                SummariseMeeting(record.Id, record.DisplayName, text);
                return;
            }

            if (text.Trim().Length == 0)
            {
                ShowHud("There is no text to summarise.", undo: false);
                return;
            }

            SummariseText(record.DisplayName, text);
        }
        catch (Exception ex)
        {
            Log.Write("Summarise", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    /// <summary>Asks the agent which group a saved item belongs in and files it there, with Undo.</summary>
    public void SuggestGroup(string id) => _ = SuggestGroupAsync(id);

    private async Task SuggestGroupAsync(string id)
    {
        HidePanels();
        if (ChosenAgent is not { } tool || SavedItems.Find(id) is not { IsDeleted: false } record)
        {
            return;
        }

        try
        {
            ShowHud("Asking " + tool.Title + "…", undo: false);
            var groups = SavedItems.Groups().Concat(Database.ListSnippets().Select(static snippet => snippet.Group)).Where(static group => group.Length > 0)
                .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            var excerpt = record.Kind switch
            {
                SavedRecord.KindNote => record.NoteText,
                SavedRecord.KindPage when record.HasText => await ReadSavedTextAsync(record, SavedRecord.FileText).ConfigureAwait(true),
                _ => "",
            };
            var request = GroupRequest(record.DisplayName, record.Address, TextLimits.Cut(excerpt, MaxGroupContextCharacters), groups);
            var command = await Task.Run(() => AgentLocator.Find(Database, tool)).ConfigureAwait(true)
                ?? throw new InvalidOperationException(tool.Title + " was not found on this PC.");
            var answer = await Task.Run(() => AgentProvider.AskAsync(tool, command, request, CancellationToken.None)).ConfigureAwait(true);
            var group = TextLimits.Cut(AgentCard.Parse(answer).PlainText.Trim().Split('\n')[0].Trim().Trim('"', '“', '”', '.'), MaxGroupCharacters);
            if (group.Length == 0)
            {
                ShowHud(tool.Title + " did not suggest a group.", undo: false);
                return;
            }

            var before = record.Group;
            SavedItems.SetGroup(id, group);
            ArmUndo("Filed under " + group, UndoScope.Snippet, () =>
            {
                SavedItems.SetGroup(id, before);
                AfterLocalChange();
            });
            AfterLocalChange();
        }
        catch (Exception ex)
        {
            Log.Write("Group", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private static string SummaryRequest(string title, string text, bool whole) =>
        (whole
            ? "Summarise this saved item in at most five short sentences. Answer with a text card."
            : "Summarise this part of a longer saved item in one short paragraph. Answer with a text card.")
        + "\nTitle: " + title + "\n" + ContentStart + "\n" + text + "\n" + ContentEnd;

    private static string GroupRequest(string title, string? address, string excerpt, IReadOnlyList<string> groups)
    {
        var request = new StringBuilder("Choose the one group this saved item belongs in. ");
        request.Append(groups.Count > 0
            ? "Use one of these groups when it fits: " + string.Join(", ", groups) + ". Otherwise "
            : "");
        request.Append("name a new group of at most three words. Answer with a text card holding only the group name.");
        request.Append("\nTitle: ").Append(title);
        if (address is { Length: > 0 })
        {
            request.Append("\nAddress: ").Append(address);
        }

        return request.Append('\n').Append(ContentStart).Append('\n').Append(excerpt).Append('\n').Append(ContentEnd).ToString();
    }

    /// <summary>Splits text at paragraph breaks into parts the agent can take at once.</summary>
    private static IReadOnlyList<string> Chunks(string text)
    {
        var chunks = new List<string>();
        var current = new StringBuilder();
        foreach (var paragraph in ReaderText.Paragraphs(text))
        {
            var rest = paragraph;
            while (rest.Length > 0)
            {
                var room = ChunkCharacters - current.Length;
                if (room <= 0)
                {
                    chunks.Add(current.ToString());
                    current.Clear();
                    continue;
                }

                var piece = TextLimits.Cut(rest, room);
                current.Append(piece).Append("\n\n");
                rest = rest[piece.Length..];
            }
        }

        if (current.Length > 0 || chunks.Count == 0)
        {
            chunks.Add(current.ToString());
        }

        return chunks.Take(MaxChunks).ToArray();
    }
}
