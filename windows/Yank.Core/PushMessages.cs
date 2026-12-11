// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>The sealed messages that go to a phone through the relay.</summary>
public static class PushMessages
{
    public const int PayloadLimit = 2048;
    public const int NoticeTitleLimit = 64;
    public const int NoticeBodyLimit = 240;

    private const long MaxLifetimeSeconds = 24 * 60 * 60;
    private const int Overhead = 1 + SyncCrypto.KeySize + SyncCrypto.GcmTagSize;
    private const string NoticeKind = "notice";

    /// <summary>
    /// Seals an alert for one phone. The title and body are cut to their limits, and the body is cut further,
    /// between characters, until the payload fits.
    /// </summary>
    public static byte[] SealNotice(AccountKeys keys, byte[] phoneDeviceId, string type, string title, string body, byte[]? noticeId, long expires, long now)
    {
        if (expires <= now || expires - now > MaxLifetimeSeconds)
        {
            throw new ArgumentException("A push message expires within a day.");
        }

        var cutBody = TextLimits.Cut(body, NoticeBodyLimit);
        var json = Encode(type, TextLimits.Cut(title, NoticeTitleLimit), cutBody, noticeId, expires);
        while (json.Length > PayloadLimit - Overhead && cutBody.Length > 0)
        {
            cutBody = TextLimits.DropLast(cutBody);
            json = Encode(type, TextLimits.Cut(title, NoticeTitleLimit), cutBody, noticeId, expires);
        }

        if (json.Length > PayloadLimit - Overhead)
        {
            throw new ArgumentException("The notice is too large for a push message.");
        }

        var salt = SyncCrypto.Random(SyncCrypto.KeySize);
        var okm = SyncCrypto.Expand(
            SyncCrypto.Extract(salt, keys.PushKey),
            SyncCrypto.Frame(SyncCrypto.Label("push"), phoneDeviceId),
            SyncCrypto.RecordOkmSize);
        var aad = SyncCrypto.Frame(SyncCrypto.Label("push-aad"), keys.AccountId, phoneDeviceId, salt);
        var sealedJson = SyncCrypto.GcmSeal(okm[..SyncCrypto.KeySize], okm[SyncCrypto.KeySize..], json, aad);
        return SyncCrypto.Concat([SyncCrypto.Version], salt, sealedJson);
    }

    private static byte[] Encode(string type, string title, string body, byte[]? noticeId, long expires)
    {
        var item = new JsonObject
        {
            ["id"] = SyncCrypto.Base64Url(SyncCrypto.Random(SyncCrypto.IdSize)),
            ["kind"] = NoticeKind,
            ["type"] = type,
            ["title"] = title,
            ["body"] = body,
            ["expires"] = expires,
        };
        if (noticeId is not null)
        {
            item["notice"] = SyncCrypto.Base64Url(noticeId);
        }

        return CanonicalJson.SerializeToUtf8Bytes(item);
    }

    /// <summary>The current time as the seconds since 1970 that push messages use.</summary>
    public static long NowSeconds() => DateTimeOffset.UtcNow.ToUnixTimeSeconds();
}
