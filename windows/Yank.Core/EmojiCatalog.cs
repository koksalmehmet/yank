// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

public sealed record EmojiEntry(string Glyph, string Name);

public static class EmojiCatalog
{
    private static readonly EmojiEntry[] Entries =
    [
        new("😀", "grinning face smile happy"),
        new("😃", "smiley face happy"),
        new("😄", "smile happy"),
        new("😁", "beaming grin"),
        new("😅", "sweat smile nervous"),
        new("😂", "joy laugh tears"),
        new("🤣", "rofl laugh"),
        new("😊", "blush smile"),
        new("😇", "innocent halo"),
        new("😉", "wink"),
        new("😍", "heart eyes love"),
        new("😘", "kiss"),
        new("😋", "yum tasty"),
        new("😎", "cool sunglasses"),
        new("🤔", "thinking"),
        new("😐", "neutral"),
        new("😑", "expressionless"),
        new("😒", "unamused"),
        new("😔", "pensive sad"),
        new("😴", "sleeping zzz"),
        new("😢", "cry sad tear"),
        new("😭", "sob cry"),
        new("😡", "angry rage"),
        new("🤯", "exploding mind blown"),
        new("🥳", "party celebrate"),
        new("👍", "thumbs up yes"),
        new("👎", "thumbs down no"),
        new("👏", "clap"),
        new("🙌", "raised hands hooray"),
        new("🙏", "please thanks pray"),
        new("💪", "muscle strong"),
        new("👀", "eyes look"),
        new("❤️", "red heart love"),
        new("💛", "yellow heart"),
        new("💙", "blue heart"),
        new("🔥", "fire hot"),
        new("✨", "sparkles"),
        new("⭐", "star"),
        new("✅", "check mark done yes"),
        new("❌", "cross mark no"),
        new("⚠️", "warning"),
        new("📌", "pin pushpin"),
        new("📎", "paperclip"),
        new("📝", "memo note"),
        new("📁", "folder file"),
        new("📄", "page document"),
        new("📅", "calendar date"),
        new("⏰", "alarm clock time"),
        new("⏳", "hourglass timer"),
        new("🔒", "lock locked"),
        new("🔑", "key"),
        new("💡", "idea light bulb"),
        new("🚀", "rocket launch"),
        new("🏠", "house home"),
        new("💻", "laptop computer"),
        new("📱", "phone mobile"),
        new("✉️", "envelope email mail"),
        new("🔗", "link"),
        new("🔎", "search magnifying glass"),
        new("☕", "coffee tea hot beverage"),
        new("🍕", "pizza"),
        new("🎉", "party popper tada celebration"),
        new("👋", "wave hello"),
        new("🤝", "handshake"),
        new("💯", "hundred perfect"),
        new("🌈", "rainbow"),
        new("☀️", "sun sunny"),
        new("🌙", "moon night"),
        new("⚡", "zap lightning"),
        new("🗑️", "wastebasket trash delete"),
        new("📋", "clipboard"),
    ];

    public static IReadOnlyList<EmojiEntry> Match(string query, int limit)
    {
        var terms = Words(query);
        var found = new List<EmojiEntry>();
        foreach (var entry in Entries)
        {
            var words = Words(entry.Name);
            if (terms.All(term => words.Any(word => word.StartsWith(term, StringComparison.Ordinal))))
            {
                found.Add(entry);
                if (found.Count >= limit)
                {
                    break;
                }
            }
        }

        return found;
    }

    private static List<string> Words(string text)
    {
        var words = new List<string>();
        var current = new System.Text.StringBuilder();
        foreach (var character in text.ToLowerInvariant())
        {
            if (char.IsLetterOrDigit(character))
            {
                current.Append(character);
                continue;
            }

            if (current.Length > 0)
            {
                words.Add(current.ToString());
                current.Clear();
            }
        }

        if (current.Length > 0)
        {
            words.Add(current.ToString());
        }

        return words;
    }
}
