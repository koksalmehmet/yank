// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text;

namespace Yank.Core;

public enum QueryMode
{
    Search,
    Snippets,
    Emoji,
    Calculator,
    Commands,
}

public enum ResultGroup
{
    Top,
    Suggestions,
    Pinned,
    Clips,
    Files,
    Snippets,
    Applications,
    Commands,
    Web,
}

public sealed class RankedItem
{
    public required string Id { get; init; }
    public required ResultGroup Group { get; init; }
    public required string Title { get; init; }
    public string Detail { get; init; } = "";
    public IReadOnlyList<string> Keywords { get; init; } = [];
    public double UsageWeight { get; init; }
    public long LastUsed { get; init; }
}

public static class QueryPrefix
{
    public static (QueryMode Mode, string Remainder) Parse(string text)
    {
        if (text.StartsWith(';'))
        {
            return (QueryMode.Snippets, text[1..].TrimStart());
        }

        if (text.StartsWith(':'))
        {
            return (QueryMode.Emoji, text[1..].TrimStart());
        }

        if (text.StartsWith('='))
        {
            return (QueryMode.Calculator, text[1..].TrimStart());
        }

        if (text.StartsWith('>'))
        {
            return (QueryMode.Commands, text[1..].TrimStart());
        }

        return (QueryMode.Search, text);
    }
}

public static class Ranking
{
    public const int KeywordPenalty = 4;
    public const int MatchPoints = 16;
    public const int WordStartBonus = 8;
    public const int FirstCharacterBonus = 8;
    public const int ConsecutiveBonus = 6;
    public const int GapPenalty = 1;
    public const int UsagePointsCap = 48;
    public const double UsagePointsPerDoubling = 8;
    private const int Unreachable = int.MinValue / 2;
    private const int LowestRealScore = int.MinValue / 4;

    public static int UsagePoints(double weight) =>
        Math.Min(UsagePointsCap, (int)Math.Round(Math.Log2(1 + weight) * UsagePointsPerDoubling));

    public static int? Score(string query, string title, IReadOnlyList<string> keywords)
    {
        var typed = Fold(query.Trim());
        if (typed.Length == 0)
        {
            return 0;
        }

        var titleScore = Match(typed, Fold(title));
        int? keywordScore = null;
        foreach (var keyword in keywords)
        {
            var score = Match(typed, Fold(keyword));
            if (score is int value && (keywordScore is null || value > keywordScore))
            {
                keywordScore = value;
            }
        }

        if (keywordScore is int bestKeyword)
        {
            keywordScore = bestKeyword - KeywordPenalty;
        }

        return (titleScore, keywordScore) switch
        {
            (int titleValue, int keywordValue) => Math.Max(titleValue, keywordValue),
            (int titleValue, null) => titleValue,
            (null, int onlyKeyword) => onlyKeyword,
            _ => null,
        };
    }

    public static bool ExactName(string query, string title)
    {
        var left = Fold(query.Trim());
        return left.Length > 0 && left == Fold(title.Trim());
    }

    public static IReadOnlyList<RankedItem> Order(string query, IReadOnlyList<RankedItem> items)
    {
        var ranked = new List<(RankedItem Item, bool Exact, int Score)>();
        foreach (var item in items)
        {
            var score = Score(query, item.Title, item.Keywords);
            if (score is not int value)
            {
                continue;
            }

            ranked.Add((item, ExactName(query, item.Title), value + UsagePoints(item.UsageWeight)));
        }

        ranked.Sort(static (left, right) =>
        {
            if (left.Exact != right.Exact)
            {
                return left.Exact ? -1 : 1;
            }

            if (left.Score != right.Score)
            {
                return right.Score.CompareTo(left.Score);
            }

            if (left.Item.UsageWeight != right.Item.UsageWeight)
            {
                return right.Item.UsageWeight.CompareTo(left.Item.UsageWeight);
            }

            var byTitle = string.Compare(left.Item.Title, right.Item.Title, StringComparison.CurrentCultureIgnoreCase);
            return byTitle != 0 ? byTitle : string.CompareOrdinal(left.Item.Id, right.Item.Id);
        });
        return ranked.ConvertAll(static entry => entry.Item);
    }

    private static int? Match(string typed, string text)
    {
        if (typed.Length == 0)
        {
            return 0;
        }

        if (typed.Length > text.Length)
        {
            return null;
        }

        var cursor = 0;
        for (var typedIndex = 0; typedIndex < typed.Length; typedIndex++)
        {
            cursor = text.IndexOf(typed[typedIndex], cursor);
            if (cursor < 0)
            {
                return null;
            }

            cursor++;
        }

        // The best gap into an index is the running maximum of score + index, so each typed
        // character keeps one value instead of a row as long as the field.
        var at = new int[typed.Length];
        Array.Fill(at, Unreachable);
        var bestBase = new long[typed.Length];
        var has = new bool[typed.Length];
        var best = Unreachable;
        for (var index = 0; index < text.Length; index++)
        {
            for (var typedIndex = typed.Length - 1; typedIndex >= 0; typedIndex--)
            {
                var nextAt = Unreachable;
                if (text[index] == typed[typedIndex])
                {
                    var points = MatchPoints;
                    if (StartsWord(text, index))
                    {
                        points += index == 0 ? WordStartBonus + FirstCharacterBonus : WordStartBonus;
                    }

                    if (typedIndex == 0)
                    {
                        nextAt = points;
                    }
                    else
                    {
                        var previousAt = at[typedIndex - 1];
                        var previousBy = has[typedIndex - 1] ? GapCarry(bestBase[typedIndex - 1], index - 1) : Unreachable;
                        var before = Math.Max(previousAt + ConsecutiveBonus, previousBy);
                        if (before > LowestRealScore)
                        {
                            nextAt = before + points;
                        }
                    }
                }

                at[typedIndex] = nextAt;
                if (nextAt > LowestRealScore)
                {
                    var based = (long)nextAt + index;
                    if (!has[typedIndex] || based > bestBase[typedIndex])
                    {
                        bestBase[typedIndex] = based;
                    }

                    has[typedIndex] = true;
                    if (typedIndex == typed.Length - 1 && nextAt > best)
                    {
                        best = nextAt;
                    }
                }
            }
        }

        return best > LowestRealScore ? best : null;
    }

    private static int GapCarry(long bestBase, int index)
    {
        var value = bestBase - index;
        if (value >= int.MaxValue)
        {
            return int.MaxValue;
        }

        if (value <= Unreachable)
        {
            return Unreachable;
        }

        return (int)value;
    }

    private static bool StartsWord(string text, int index) =>
        char.IsLetterOrDigit(text[index]) && (index == 0 || !char.IsLetterOrDigit(text[index - 1]));

    private static string Fold(string text)
    {
        if (Ascii.IsValid(text))
        {
            return text.ToLowerInvariant();
        }

        var decomposed = text.Normalize(NormalizationForm.FormD);
        var builder = new StringBuilder(decomposed.Length);
        foreach (var character in decomposed)
        {
            if (CharUnicodeInfo.GetUnicodeCategory(character) == UnicodeCategory.NonSpacingMark)
            {
                continue;
            }

            builder.Append(char.ToLowerInvariant(character == 'ı' ? 'i' : character));
        }

        return builder.ToString();
    }
}
