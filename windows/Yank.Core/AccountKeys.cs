// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Buffers.Binary;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace Yank.Core;

public sealed class AccountKeys
{
    public required byte[] Seed { get; init; }
    public required byte[] AccountId { get; init; }
    public required byte[] AuthorityKey { get; init; }
    public required byte[] AuthorityPublic { get; init; }
    public required byte[] DataKey { get; init; }
    public required byte[] PushKey { get; init; }
    public required byte[] InboxScalar { get; init; }
    public required byte[] InboxPublic { get; init; }
    public required byte[] XWingSeed { get; init; }
    public required string RecoveryKey { get; init; }

    public static AccountKeys FromSeed(ReadOnlySpan<byte> seed)
    {
        if (seed.Length != SyncCrypto.SeedSize)
        {
            throw new ArgumentException("An account seed is 20 bytes.", nameof(seed));
        }

        var seedBytes = seed.ToArray();
        var prk = SyncCrypto.Extract(SyncCrypto.Label("seed"), seedBytes);
        var accountId = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("account-id")), SyncCrypto.IdSize);
        var authority = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("authority-key")), SyncCrypto.KeySize);
        var dataKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("data-key")), SyncCrypto.KeySize);
        var pushKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("push-key")), SyncCrypto.KeySize);
        var inbox = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("inbox-key")), SyncCrypto.KeySize);
        var xwingSeed = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("inbox-xwing-seed")), SyncCrypto.KeySize);
        return new AccountKeys
        {
            Seed = seedBytes,
            AccountId = accountId,
            AuthorityKey = authority,
            AuthorityPublic = SyncCrypto.X25519Public(authority),
            DataKey = dataKey,
            PushKey = pushKey,
            InboxScalar = inbox,
            InboxPublic = SyncCrypto.X25519Public(inbox),
            XWingSeed = xwingSeed,
            RecoveryKey = FormatRecovery(seedBytes),
        };
    }

    public byte[] InboxRecord()
    {
        var xwing = PostQuantum.XWingWorks ? PostQuantum.XWingPublic(XWingSeed) : [];
        var length = new byte[2];
        BinaryPrimitives.WriteUInt16BigEndian(length, (ushort)xwing.Length);
        return SyncCrypto.Concat([SyncCrypto.Version], InboxPublic, length, xwing, new byte[2]);
    }

    public byte[] AuthorityProof(ReadOnlySpan<byte> serverPublic, ReadOnlySpan<byte> challengeId, ReadOnlySpan<byte> jkt, string serverAddress)
    {
        if (serverPublic.Length != SyncCrypto.KeySize || challengeId.Length != SyncCrypto.IdSize || jkt.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("The authority proof inputs have the wrong length.");
        }

        if (string.IsNullOrEmpty(serverAddress))
        {
            throw new ArgumentException("The authority proof needs the server address.", nameof(serverAddress));
        }

        var shared = SyncCrypto.X25519Agree(AuthorityKey, serverPublic);
        var prk = SyncCrypto.Extract(Encoding.ASCII.GetBytes("yank-sync/1/authority-proof"), shared);
        var proofKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("authority-proof-key")), SyncCrypto.KeySize);
        var message = SyncCrypto.Frame(
            SyncCrypto.Label("authority-proof"),
            AccountId,
            challengeId.ToArray(),
            jkt.ToArray(),
            Encoding.ASCII.GetBytes(serverAddress));
        return HMACSHA256.HashData(proofKey, message);
    }

    public static AccountKeys CreateNew() => FromSeed(SyncCrypto.Random(SyncCrypto.SeedSize));

    public static AccountKeys FromRecoveryKey(string text)
    {
        var bits = SyncCrypto.CharsToBits(text);
        if (bits.Length < SyncCrypto.SeedSize)
        {
            throw new FormatException("That recovery key is too short.");
        }

        var seed = bits[..SyncCrypto.SeedSize];
        var keys = FromSeed(seed);
        if (!string.Equals(Normalize(keys.RecoveryKey), Normalize(text), StringComparison.Ordinal))
        {
            throw new FormatException("That recovery key does not match its check characters.");
        }

        return keys;
    }

    public static string FormatRecovery(ReadOnlySpan<byte> seed)
    {
        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("recovery-check"), seed.ToArray()));
        return SyncCrypto.Group4(SyncCrypto.BitsToChars(seed, 32) + SyncCrypto.BitsToChars(check, 4));
    }

    private static string Normalize(string text) => text
        .Replace("-", "", StringComparison.Ordinal)
        .Replace(" ", "", StringComparison.Ordinal)
        .ToUpperInvariant()
        .Replace('O', '0')
        .Replace('I', '1')
        .Replace('L', '1');
}

public static class ServerAddress
{
    public static string Canonical(string text)
    {
        var trimmed = text.Trim();
        if (!trimmed.Contains("://", StringComparison.Ordinal))
        {
            trimmed = "https://" + trimmed;
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) || string.IsNullOrEmpty(uri.Host))
        {
            throw new FormatException("The server address needs a host.");
        }

        if (uri.Scheme is not "https" and not "http")
        {
            throw new FormatException("The server address must be http or https.");
        }

        if (!string.IsNullOrEmpty(uri.UserInfo) || !string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment))
        {
            throw new FormatException("The server address cannot include a user, a query or a fragment.");
        }

        if (uri.AbsolutePath is not "/" and not "")
        {
            throw new FormatException("The server address cannot include a path.");
        }

        var port = uri.IsDefaultPort ? uri.Scheme == "https" ? 443 : 80 : uri.Port;
        var host = uri.HostNameType == UriHostNameType.IPv6
            ? "[" + Ipv6Text(Ipv6Literal(uri)) + "]"
            : uri.IdnHost.ToLowerInvariant();
        return $"{uri.Scheme.ToLowerInvariant()}://{host}:{port}";
    }

    private static string Ipv6Literal(Uri uri)
    {
        var literal = uri.DnsSafeHost;
        if (literal.StartsWith('[') && literal.EndsWith(']') && literal.Length >= 2)
        {
            literal = literal[1..^1];
        }

        if (literal.Contains('%') || uri.Host.Contains('%'))
        {
            throw new FormatException("The server address cannot include an IPv6 zone.");
        }

        return literal;
    }

    private const int Ipv6Groups = 8;
    private const int ShortestCompressedRun = 2;

    // RFC 5952 text, as the WHATWG URL standard writes it for the same address, so a browser and
    // this app produce the same server address bytes for pairing.
    private static string Ipv6Text(string literal)
    {
        if (!IPAddress.TryParse(literal, out var address) || address.AddressFamily != AddressFamily.InterNetworkV6)
        {
            throw new FormatException("The server address has an invalid IPv6 host.");
        }

        if (address.ScopeId != 0)
        {
            throw new FormatException("The server address cannot include an IPv6 zone.");
        }

        var bytes = address.GetAddressBytes();
        var groups = new int[Ipv6Groups];
        for (var index = 0; index < Ipv6Groups; index++)
        {
            groups[index] = (bytes[index * 2] << 8) | bytes[index * 2 + 1];
        }

        var runStart = -1;
        var runLength = 0;
        for (var index = 0; index < Ipv6Groups;)
        {
            if (groups[index] != 0)
            {
                index++;
                continue;
            }

            var start = index;
            while (index < Ipv6Groups && groups[index] == 0)
            {
                index++;
            }

            if (index - start > runLength)
            {
                runStart = start;
                runLength = index - start;
            }
        }

        if (runLength < ShortestCompressedRun)
        {
            runStart = -1;
        }

        var text = new StringBuilder();
        for (var index = 0; index < Ipv6Groups; index++)
        {
            if (index == runStart)
            {
                text.Append("::");
                index += runLength - 1;
                continue;
            }

            if (text.Length > 0 && text[^1] != ':')
            {
                text.Append(':');
            }

            text.Append(groups[index].ToString("x", CultureInfo.InvariantCulture));
        }

        return text.ToString();
    }

    public static bool AllowsPlainHttp(string canonical)
    {
        var uri = new Uri(canonical);
        if (uri.Scheme != "http")
        {
            return true;
        }

        return uri.IsLoopback;
    }
}

public static class ProtocolJson
{
    public static string String(string? value)
    {
        if (value is null)
        {
            return "null";
        }

        var builder = new StringBuilder(value.Length + 2);
        builder.Append('"');
        foreach (var c in value)
        {
            switch (c)
            {
                case '"': builder.Append("\\\""); break;
                case '\\': builder.Append("\\\\"); break;
                case '\b': builder.Append("\\b"); break;
                case '\f': builder.Append("\\f"); break;
                case '\n': builder.Append("\\n"); break;
                case '\r': builder.Append("\\r"); break;
                case '\t': builder.Append("\\t"); break;
                default:
                    if (c < 0x20)
                    {
                        builder.Append("\\u");
                        builder.Append(((int)c).ToString("x4"));
                    }
                    else
                    {
                        builder.Append(c);
                    }

                    break;
            }
        }

        builder.Append('"');
        return builder.ToString();
    }

    public static byte[] Utf8(string json) => Encoding.UTF8.GetBytes(json);
}
