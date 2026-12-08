// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.RegularExpressions;

namespace Yank.Core;

/// <summary>
/// The rule-based clean-up of dictated text: fillers out, punctuation said aloud turned into marks, spacing and capitals put right,
/// then the person's own word replacements. It works on the English the engine writes; for other languages only spacing, capitals and
/// replacements apply. No AI is involved.
/// </summary>
public static class SpokenCleanup
{
    public const string VerbatimStyle = "verbatim";
    public const string CasualStyle = "casual";
    public const string EnglishLanguage = "en";

    private const RegexOptions Options = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant;
    private static readonly TimeSpan MatchTimeout = TimeSpan.FromSeconds(2);

    private static readonly Regex Fillers = new(@"\b(?:um+|uh+|er+|erm|ah+|hmm+|mm+)\b[,.]?\s*", Options, MatchTimeout);
    private static readonly Regex SpaceBeforeMark = new(@"\s+([,.;:!?])", RegexOptions.CultureInvariant, MatchTimeout);
    private static readonly Regex MarkWithoutSpace = new(@"([,;:!?])(?=[\p{L}\p{N}])", RegexOptions.CultureInvariant, MatchTimeout);
    private static readonly Regex SentenceStart = new(@"(^|[.!?]\s+|\n\s*)(\p{Ll})", RegexOptions.CultureInvariant, MatchTimeout);
    private static readonly Regex LoneI = new(@"\bi\b", RegexOptions.CultureInvariant, MatchTimeout);
    private static readonly Regex Spaces = new(@"[ \t]+", RegexOptions.CultureInvariant, MatchTimeout);

    private static readonly (Regex Pattern, string Mark)[] SpokenMarks = new (string Words, string Mark)[]
    {
        ("new paragraph", "\n\n"),
        ("new line", "\n"),
        ("question mark", "?"),
        ("exclamation mark", "!"),
        ("exclamation point", "!"),
        ("full stop", "."),
        ("period", "."),
        ("comma", ","),
        ("semicolon", ";"),
        ("colon", ":"),
        ("open quote", "“"),
        ("close quote", "”"),
    }.Select(static pair => (new Regex($@"\s*\b{Regex.Escape(pair.Words)}\b[,.]?", Options, MatchTimeout), pair.Mark)).ToArray();

    /// <summary>Cleans <paramref name="raw"/>. The verbatim style keeps the words as heard and applies only the replacements.</summary>
    public static string Clean(string raw, IReadOnlyList<WordReplacement> replacements, string? style, bool english)
    {
        var text = raw.Trim();
        if (text.Length == 0)
        {
            return "";
        }

        if (style == VerbatimStyle)
        {
            return ApplyReplacements(text, replacements);
        }

        if (english)
        {
            text = Fillers.Replace(text, "");
            foreach (var (pattern, mark) in SpokenMarks)
            {
                text = pattern.Replace(text, _ => mark);
            }

            text = LoneI.Replace(text, "I");
        }

        text = SpaceBeforeMark.Replace(text, "$1");
        var spaced = text;
        text = MarkWithoutSpace.Replace(spaced, match => IsInsideNumber(spaced, match.Index) ? match.Value : match.Value + " ");
        text = Spaces.Replace(text, " ").Replace(" \n", "\n", StringComparison.Ordinal).Replace("\n ", "\n", StringComparison.Ordinal).Trim();
        text = SentenceStart.Replace(text, static match => match.Groups[1].Value + match.Groups[2].Value.ToUpperInvariant());
        text = ApplyReplacements(text, replacements);
        return style == CasualStyle ? text.TrimEnd('.') : text;
    }

    /// <summary>True when the mark at <paramref name="index"/> has a digit on both sides, as in 10:30 or 1,000. The pattern guarantees a character after it.</summary>
    private static bool IsInsideNumber(string text, int index) => index > 0 && char.IsDigit(text[index - 1]) && char.IsDigit(text[index + 1]);

    /// <summary>Swaps each whole word or phrase the person listed, ignoring case in the word that was heard.</summary>
    public static string ApplyReplacements(string text, IReadOnlyList<WordReplacement> replacements)
    {
        var result = text;
        foreach (var replacement in replacements)
        {
            if (string.IsNullOrWhiteSpace(replacement.From))
            {
                continue;
            }

            var pattern = new Regex($@"(?<![\p{{L}}\p{{N}}]){Regex.Escape(replacement.From)}(?![\p{{L}}\p{{N}}])", Options, MatchTimeout);
            result = pattern.Replace(result, _ => replacement.To);
        }

        return result;
    }
}
