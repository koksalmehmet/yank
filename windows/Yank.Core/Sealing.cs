// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;

namespace Yank.Core;

public sealed class InboxNeedsAnotherDeviceException : Exception
{
    public const string Notice = "Another device can import some inbox items. Yank left them waiting.";

    public InboxNeedsAnotherDeviceException()
        : base(Notice)
    {
    }
}

public static class Sealing
{
    public static byte[] RecordInfo(string collection, ReadOnlySpan<byte> recordId) =>
        SyncCrypto.Frame(SyncCrypto.Label("record"), Encoding.UTF8.GetBytes(collection), recordId.ToArray());

    public static byte[] RecordAad(ReadOnlySpan<byte> accountId, string collection, ReadOnlySpan<byte> recordId, ReadOnlySpan<byte> writeSalt) =>
        SyncCrypto.Frame(
            SyncCrypto.Label("record-aad"),
            SyncCrypto.U64(1),
            accountId.ToArray(),
            Encoding.UTF8.GetBytes(collection),
            recordId.ToArray(),
            writeSalt.ToArray());

    public static (byte[] Key, byte[] Nonce, byte[] Prk, byte[] Okm) RecordKeys(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> writeSalt, string collection, ReadOnlySpan<byte> recordId)
    {
        var info = RecordInfo(collection, recordId);
        var prk = SyncCrypto.Extract(writeSalt, dataKey);
        var okm = SyncCrypto.Expand(prk, info, SyncCrypto.RecordOkmSize);
        return (okm[..SyncCrypto.KeySize], okm[SyncCrypto.KeySize..], prk, okm);
    }

    public static byte[] SealRecord(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> accountId, string collection, ReadOnlySpan<byte> recordId, ReadOnlySpan<byte> writeSalt, ReadOnlySpan<byte> json)
    {
        var keys = RecordKeys(dataKey, writeSalt, collection, recordId);
        var aad = RecordAad(accountId, collection, recordId, writeSalt);
        return SyncCrypto.Concat([SyncCrypto.Version], SyncCrypto.GcmSeal(keys.Key, keys.Nonce, SyncCrypto.Pad(json), aad));
    }

    public static byte[] OpenRecord(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> accountId, string collection, ReadOnlySpan<byte> recordId, ReadOnlySpan<byte> writeSalt, ReadOnlySpan<byte> ciphertext)
    {
        if (ciphertext.Length < 1 || ciphertext[0] != SyncCrypto.Version)
        {
            throw new CryptographicException("The record version is not recognised.");
        }

        var keys = RecordKeys(dataKey, writeSalt, collection, recordId);
        var aad = RecordAad(accountId, collection, recordId, writeSalt);
        var padded = SyncCrypto.GcmOpen(keys.Key, keys.Nonce, ciphertext[1..], aad);
        if (!SyncCrypto.TryUnpad(padded, out var json))
        {
            throw new CryptographicException("The record padding is not valid.");
        }

        return json;
    }

    /// <summary>Opens a record with the data key it was sealed under: the newest key first, then each older one.</summary>
    public static byte[] OpenRecord(AccountKeys keys, string collection, ReadOnlySpan<byte> recordId, ReadOnlySpan<byte> writeSalt, ReadOnlySpan<byte> ciphertext)
    {
        for (var position = keys.KeyCount - 1; position > 0; position--)
        {
            try
            {
                return OpenRecord(keys.DataKeys[position], keys.AccountId, collection, recordId, writeSalt, ciphertext);
            }
            catch (CryptographicException)
            {
                continue;
            }
        }

        return OpenRecord(keys.DataKeys[0], keys.AccountId, collection, recordId, writeSalt, ciphertext);
    }

    public static byte[] SealFile(ReadOnlySpan<byte> fileId, ReadOnlySpan<byte> fileKey, ReadOnlySpan<byte> plaintext)
    {
        if (fileId.Length != SyncCrypto.IdSize || fileKey.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("A file id is 16 bytes and a file key is 32 bytes.");
        }

        var aad = SyncCrypto.Frame(SyncCrypto.Label("file-chunk"), fileId.ToArray());
        var chunks = plaintext.Length == 0 ? 1 : (plaintext.Length + SyncCrypto.FileChunkSize - 1) / SyncCrypto.FileChunkSize;
        var parts = new List<byte[]> { new byte[] { SyncCrypto.Version } };
        for (var i = 0; i < chunks; i++)
        {
            var start = i * SyncCrypto.FileChunkSize;
            var length = Math.Min(SyncCrypto.FileChunkSize, plaintext.Length - start);
            var slice = length <= 0 ? ReadOnlySpan<byte>.Empty : plaintext.Slice(start, length);
            parts.Add(SyncCrypto.GcmSeal(fileKey, SyncCrypto.ChunkNonce(i, i == chunks - 1), slice, aad));
        }

        return SyncCrypto.Concat([.. parts]);
    }

    public static byte[] OpenFile(ReadOnlySpan<byte> fileId, ReadOnlySpan<byte> fileKey, ReadOnlySpan<byte> stored, int expectedLength, ReadOnlySpan<byte> expectedSha256)
    {
        if (stored.Length < 1 || stored[0] != SyncCrypto.Version)
        {
            throw new CryptographicException("The file version is not recognised.");
        }

        var aad = SyncCrypto.Frame(SyncCrypto.Label("file-chunk"), fileId.ToArray());
        var chunks = expectedLength == 0 ? 1 : (expectedLength + SyncCrypto.FileChunkSize - 1) / SyncCrypto.FileChunkSize;
        var plain = new List<byte>(expectedLength);
        var rest = stored[1..];
        var offset = 0;
        for (var i = 0; i < chunks; i++)
        {
            var plainSize = Math.Min(SyncCrypto.FileChunkSize, expectedLength - i * SyncCrypto.FileChunkSize);
            if (expectedLength == 0)
            {
                plainSize = 0;
            }

            var size = plainSize + SyncCrypto.GcmTagSize;
            if (offset + size > rest.Length)
            {
                throw new CryptographicException("The file is missing a chunk.");
            }

            var part = SyncCrypto.GcmOpen(fileKey, SyncCrypto.ChunkNonce(i, i == chunks - 1), rest.Slice(offset, size), aad);
            plain.AddRange(part);
            offset += size;
        }

        if (offset != rest.Length)
        {
            throw new CryptographicException("The file has trailing bytes.");
        }

        var bytes = plain.ToArray();
        if (bytes.Length != expectedLength || !SyncCrypto.FixedTimeEquals(SyncCrypto.Sha256(bytes), expectedSha256))
        {
            throw new CryptographicException("The file does not match the record.");
        }

        return bytes;
    }

    public static byte[] InboxInfo(ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> itemId) =>
        SyncCrypto.Frame(SyncCrypto.Label("inbox"), accountId.ToArray(), itemId.ToArray());

    public static byte[] OpenInbox(ReadOnlySpan<byte> inboxScalar, ReadOnlySpan<byte> inboxPublic, ReadOnlySpan<byte> xwingSeed, ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> itemId, ReadOnlySpan<byte> encapsulated, ReadOnlySpan<byte> ciphertext)
    {
        byte[] padded;
        if (encapsulated.Length == SyncCrypto.X25519Size)
        {
            padded = SyncCrypto.HpkeOpen(SyncCrypto.HpkeModeBase, inboxScalar, inboxPublic, ReadOnlySpan<byte>.Empty, encapsulated, ciphertext, InboxInfo(accountId, itemId), ReadOnlySpan<byte>.Empty);
        }
        else if (encapsulated.Length == PostQuantum.XWingEncapsulatedSize)
        {
            var info = SyncCrypto.Frame(SyncCrypto.Label("inbox-pq"), accountId.ToArray(), itemId.ToArray());
            padded = PostQuantum.OpenXWing(xwingSeed, info, encapsulated, ciphertext);
        }
        else
        {
            throw new CryptographicException("The inbox item uses an unknown seal.");
        }

        if (!SyncCrypto.TryUnpad(padded, out var json))
        {
            throw new CryptographicException("The inbox item padding is not valid.");
        }

        return json;
    }

    public static (byte[] Key, byte[] Ciphertext) SealShare(ReadOnlySpan<byte> shareId, ReadOnlySpan<byte> json, ReadOnlySpan<byte> key)
    {
        if (shareId.Length != SyncCrypto.IdSize)
        {
            throw new ArgumentException("A share id is 16 bytes.", nameof(shareId));
        }

        var material = key.Length == 0 ? SyncCrypto.Random(SyncCrypto.KeySize) : key.ToArray();
        if (material.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("A share key is 32 bytes.", nameof(key));
        }

        var salt = new byte[SyncCrypto.KeySize];
        var prk = SyncCrypto.Extract(salt, material);
        var okm = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("share"), shareId.ToArray()), SyncCrypto.RecordOkmSize);
        var aad = SyncCrypto.Frame(SyncCrypto.Label("share-aad"), SyncCrypto.U64(1), shareId.ToArray());
        var ciphertext = SyncCrypto.Concat([SyncCrypto.Version], SyncCrypto.GcmSeal(okm[..SyncCrypto.KeySize], okm[SyncCrypto.KeySize..], SyncCrypto.Pad(json), aad));
        return (material, ciphertext);
    }

    public const string SeparateWebClientHostError =
        "Web client address must use a separate hostname outside your sync server’s domain.";

    public const string PlainHttpWebClientError =
        "Web client address must use https unless the web client runs on this computer.";

    public static string WebClientOrigin(string raw)
    {
        var canonical = ServerAddress.Canonical(raw);
        if (!ServerAddress.AllowsPlainHttp(canonical))
        {
            throw new FormatException(PlainHttpWebClientError);
        }

        return StripDefaultPort(canonical);
    }

    public static bool IsApiHostCoveredByClient(string webClientOrigin, string serverAddress)
    {
        var clientHost = NormalizedHost(webClientOrigin);
        var apiHost = NormalizedHost(serverAddress);
        if (string.IsNullOrEmpty(clientHost) || string.IsNullOrEmpty(apiHost))
        {
            return false;
        }

        return string.Equals(apiHost, clientHost, StringComparison.Ordinal)
            || apiHost.EndsWith("." + clientHost, StringComparison.Ordinal);
    }

    private static string NormalizedHost(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            return "";
        }

        var withScheme = trimmed.Contains("://", StringComparison.Ordinal) ? trimmed : "https://" + trimmed;
        if (!Uri.TryCreate(withScheme, UriKind.Absolute, out var uri))
        {
            return "";
        }

        return uri.Host.Trim('[', ']', '.').ToLowerInvariant();
    }

    public static string ShareLink(string webClientOrigin, string serverAddress, ReadOnlySpan<byte> shareId, ReadOnlySpan<byte> key)
    {
        var client = WebClientOrigin(webClientOrigin);
        var server = StripDefaultPort(ServerAddress.Canonical(serverAddress));
        if (IsApiHostCoveredByClient(client, server))
        {
            throw new InvalidOperationException(SeparateWebClientHostError);
        }

        return client + "/#/s/" + Uri.EscapeDataString(server) + "/" + SyncCrypto.Hex(shareId) + "/" + SyncCrypto.Base64Url(key);
    }

    public static string StripDefaultPort(string canonicalAddress)
    {
        var trimmed = canonicalAddress.Trim().TrimEnd('/');
        if (trimmed.StartsWith("https://", StringComparison.Ordinal) && trimmed.EndsWith(":443", StringComparison.Ordinal))
        {
            return trimmed[..^4];
        }

        if (trimmed.StartsWith("http://", StringComparison.Ordinal) && trimmed.EndsWith(":80", StringComparison.Ordinal))
        {
            return trimmed[..^3];
        }

        return trimmed;
    }

    public static string TextShareJson(string text, string? name)
    {
        var json = "{\"v\":1,\"kind\":\"text\",\"text\":" + ProtocolJson.String(text);
        if (!string.IsNullOrEmpty(name))
        {
            json += ",\"name\":" + ProtocolJson.String(name);
        }

        return json + "}";
    }

    public static string ImageShareJson(ReadOnlySpan<byte> pngBytes, string? name)
    {
        var filename = !string.IsNullOrWhiteSpace(name) && name.EndsWith(".png", StringComparison.OrdinalIgnoreCase)
            ? name
            : "clip.png";
        return "{\"v\":1,\"kind\":\"image\",\"name\":" + ProtocolJson.String(filename)
            + ",\"mime\":\"image/png\",\"data\":" + ProtocolJson.String(SyncCrypto.Base64Url(pngBytes)) + "}";
    }
}
