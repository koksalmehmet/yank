// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

public static class TextLimits
{
    /// <summary>How many characters (Unicode scalar values) the text holds.</summary>
    public static int Count(string text) => text.EnumerateRunes().Count();

    /// <summary>The start of the text with at most the given number of characters, cut between characters.</summary>
    public static string Cut(string text, int limit)
    {
        var length = 0;
        var end = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (length == limit)
            {
                break;
            }

            length++;
            end += rune.Utf16SequenceLength;
        }

        return text[..end];
    }

    /// <summary>The start of the text that takes at most the given number of bytes as UTF-8, cut between characters.</summary>
    public static string CutToBytes(string text, int limit)
    {
        var bytes = 0;
        var end = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            bytes += rune.Utf8SequenceLength;
            if (bytes > limit)
            {
                break;
            }

            end += rune.Utf16SequenceLength;
        }

        return text[..end];
    }

    /// <summary>The text without its last character, cut between characters.</summary>
    public static string DropLast(string text) =>
        text.Length == 0 ? text : text[..^(text.Length > 1 && char.IsLowSurrogate(text[^1]) ? 2 : 1)];
}
