// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>A short message between a person's own devices, kept in the `notices` collection. It never changes once written.</summary>
public sealed record Notice(
    string Id,
    string Type,
    string From,
    string? To,
    long CreatedAt,
    long Expires,
    string? Title,
    string? Body,
    string? Text,
    JsonObject? Detail)
{
    public const string Collection = "notices";
    public const string KeepAwake = "keep-awake";
    public const string Meeting = "meeting";
    public const string TypedText = "typed-text";
    public const int MaxTitleCharacters = 64;
    public const int MaxBodyCharacters = 240;
    public const int MaxTypedTextCharacters = 4096;

    /// <summary>How long an alert stays valid.</summary>
    public static readonly TimeSpan AlertLifetime = TimeSpan.FromDays(1);

    /// <summary>How long typed text stays valid. It is meant for the moment, not for later.</summary>
    public static readonly TimeSpan TypedTextLifetime = TimeSpan.FromMinutes(5);

    /// <summary>How far a sender's clock may run ahead of this one before a notice from it is not believed.</summary>
    public static readonly TimeSpan ClockSkew = TimeSpan.FromSeconds(30);

    private const string NoticeKey = "notice";
    private const string DeletedKey = "deletedAt";

    public bool IsExpired(long nowMillis) => Expires <= nowMillis;

    /// <summary>
    /// Whether typed text may be typed now: it was written within the last 5 minutes, not by a clock running ahead, and it never claimed to
    /// last longer than 5 minutes. Another build could write a longer one, and it must not be typed whenever this computer next syncs.
    /// </summary>
    public bool IsFreshTypedText(long nowMillis)
    {
        var lifetime = (long)TypedTextLifetime.TotalMilliseconds;
        return CreatedAt <= nowMillis + (long)ClockSkew.TotalMilliseconds && nowMillis - CreatedAt <= lifetime && Expires <= CreatedAt + lifetime;
    }

    /// <summary>Whether the device with this id (32 hex digits) acts on the notice.</summary>
    public bool IsAddressedTo(string deviceIdHex) => To is null || string.Equals(To, deviceIdHex, StringComparison.Ordinal);

    public static Notice Alert(string type, string sender, string? recipient, string title, string body, JsonObject detail, long nowMillis) =>
        new(NewId(), type, sender, recipient, nowMillis, nowMillis + (long)AlertLifetime.TotalMilliseconds, TextLimits.Cut(title, MaxTitleCharacters), TextLimits.Cut(body, MaxBodyCharacters), null, detail);

    public static Notice Typed(string text, string sender, string recipient, long nowMillis) =>
        new(NewId(), TypedText, sender, recipient, nowMillis, nowMillis + (long)TypedTextLifetime.TotalMilliseconds, null, null, TextLimits.Cut(text, MaxTypedTextCharacters), null);

    public static string NewId() => SyncCrypto.Hex(SyncCrypto.Random(SyncCrypto.IdSize));

    public JsonObject Encode()
    {
        var fields = new JsonObject
        {
            ["type"] = Type,
            ["from"] = From,
            ["createdAt"] = CreatedAt,
            ["expires"] = Expires,
        };
        if (To is not null)
        {
            fields["to"] = To;
        }

        if (Title is not null)
        {
            fields["title"] = Title;
        }

        if (Body is not null)
        {
            fields["body"] = Body;
        }

        if (Text is not null)
        {
            fields["text"] = Text;
        }

        if (Detail is not null)
        {
            fields["detail"] = Detail.DeepClone();
        }

        return new JsonObject { [NoticeKey] = fields };
    }

    /// <summary>The deletion that replaces a notice for good.</summary>
    public static JsonObject EncodeDeleted(long nowMillis) => new() { [DeletedKey] = nowMillis };

    public static bool IsDeleted(JsonObject item) => item.ContainsKey(DeletedKey);

    /// <summary>The notice an item holds, or null for a deletion or an item that is not a notice this build can read.</summary>
    public static Notice? Decode(string id, JsonObject item)
    {
        if (item[NoticeKey] is not JsonObject fields
            || !TryText(fields["type"], out var type)
            || !TryText(fields["from"], out var sender)
            || !TryNumber(fields["createdAt"], out var createdAt)
            || !TryNumber(fields["expires"], out var expires))
        {
            return null;
        }

        return new Notice(
            id,
            type,
            sender,
            TryText(fields["to"], out var recipient) ? recipient : null,
            Timestamps.ToMilliseconds(createdAt),
            Timestamps.ToMilliseconds(expires),
            TryText(fields["title"], out var title) ? TextLimits.Cut(title, MaxTitleCharacters) : null,
            TryText(fields["body"], out var body) ? TextLimits.Cut(body, MaxBodyCharacters) : null,
            TryText(fields["text"], out var text) ? TextLimits.Cut(text, MaxTypedTextCharacters) : null,
            fields["detail"] as JsonObject);
    }

    private static bool TryText(JsonNode? node, out string text)
    {
        text = "";
        if (node is JsonValue value && value.TryGetValue<string>(out var found))
        {
            text = found;
            return true;
        }

        return false;
    }

    private static bool TryNumber(JsonNode? node, out long number)
    {
        number = 0;
        return node is JsonValue value && value.TryGetValue<long>(out number);
    }
}
