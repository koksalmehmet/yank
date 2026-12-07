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
    public const int MaxChainKeys = 16;

    public required byte[] Chain { get; init; }
    public required byte[] AccountId { get; init; }
    public required byte[] AuthorityKey { get; init; }
    public required byte[] AuthorityPublic { get; init; }

    /// <summary>The data key of every key in the chain, by position, oldest first. The last one seals records.</summary>
    public required IReadOnlyList<byte[]> DataKeys { get; init; }
    public required byte[] PushKey { get; init; }
    public required byte[] InboxScalar { get; init; }
    public required byte[] InboxPublic { get; init; }
    public required byte[] XWingSeed { get; init; }

    public int KeyCount => DataKeys.Count;
    public byte[] DataKey => DataKeys[^1];

    public static bool IsChainSize(int length) =>
        length >= SyncCrypto.SeedSize && length <= SyncCrypto.SeedSize * MaxChainKeys && length % SyncCrypto.SeedSize == 0;

    /// <summary>How many keys the chain of an epoch holds: all of them up to 16, then the first key and the newest 15.</summary>
    public static int KeysInChain(int epoch) => Math.Min(epoch + 1, MaxChainKeys);

    /// <summary>The key at one position of a chain.</summary>
    public static byte[] KeyOf(ReadOnlySpan<byte> chain, int position) =>
        chain.Slice(position * SyncCrypto.SeedSize, SyncCrypto.SeedSize).ToArray();

    /// <summary>The chain after one more rotation. A full chain keeps its first key and drops the one after it.</summary>
    public static byte[] ChainAfter(ReadOnlySpan<byte> chain, ReadOnlySpan<byte> newKey)
    {
        if (!IsChainSize(chain.Length) || newKey.Length != SyncCrypto.SeedSize)
        {
            throw new ArgumentException("The key chain or the new key has the wrong length.");
        }

        return chain.Length < SyncCrypto.SeedSize * MaxChainKeys
            ? SyncCrypto.Concat(chain.ToArray(), newKey.ToArray())
            : SyncCrypto.Concat(chain[..SyncCrypto.SeedSize].ToArray(), chain[(SyncCrypto.SeedSize * 2)..].ToArray(), newKey.ToArray());
    }

    /// <summary>
    /// The account id, push key, inbox key and X-Wing seed come from the first key; the authority key and the
    /// data key of the newest epoch come from the last. A stored 20-byte seed is a chain of one key.
    /// </summary>
    public static AccountKeys FromChain(ReadOnlySpan<byte> chain)
    {
        if (!IsChainSize(chain.Length))
        {
            throw new ArgumentException("An account key chain is 20 to 320 bytes in steps of 20.", nameof(chain));
        }

        var chainBytes = chain.ToArray();
        var keyCount = chainBytes.Length / SyncCrypto.SeedSize;
        var first = SyncCrypto.Extract(SyncCrypto.Label("seed"), KeyOf(chainBytes, 0));
        var last = SyncCrypto.Extract(SyncCrypto.Label("seed"), KeyOf(chainBytes, keyCount - 1));
        var dataKeys = new List<byte[]>(keyCount);
        for (var position = 0; position < keyCount; position++)
        {
            var epochPrk = SyncCrypto.Extract(SyncCrypto.Label("seed"), KeyOf(chainBytes, position));
            dataKeys.Add(SyncCrypto.Expand(epochPrk, SyncCrypto.Frame(SyncCrypto.Label("data-key")), SyncCrypto.KeySize));
        }

        var authority = SyncCrypto.Expand(last, SyncCrypto.Frame(SyncCrypto.Label("authority-key")), SyncCrypto.KeySize);
        var inbox = SyncCrypto.Expand(first, SyncCrypto.Frame(SyncCrypto.Label("inbox-key")), SyncCrypto.KeySize);
        return new AccountKeys
        {
            Chain = chainBytes,
            AccountId = SyncCrypto.Expand(first, SyncCrypto.Frame(SyncCrypto.Label("account-id")), SyncCrypto.IdSize),
            AuthorityKey = authority,
            AuthorityPublic = SyncCrypto.X25519Public(authority),
            DataKeys = dataKeys,
            PushKey = SyncCrypto.Expand(first, SyncCrypto.Frame(SyncCrypto.Label("push-key")), SyncCrypto.KeySize),
            InboxScalar = inbox,
            InboxPublic = SyncCrypto.X25519Public(inbox),
            XWingSeed = SyncCrypto.Expand(first, SyncCrypto.Frame(SyncCrypto.Label("inbox-xwing-seed")), SyncCrypto.KeySize),
        };
    }

    public byte[] InboxRecord()
    {
        var xwing = PostQuantum.XWingWorks ? PostQuantum.XWingPublic(XWingSeed) : [];
        var length = new byte[2];
        BinaryPrimitives.WriteUInt16BigEndian(length, (ushort)xwing.Length);
        return SyncCrypto.Concat([SyncCrypto.Version], InboxPublic, length, xwing, new byte[2]);
    }

    public byte[] AuthorityProof(ReadOnlySpan<byte> serverPublic, ReadOnlySpan<byte> challengeId, ReadOnlySpan<byte> jkt, string serverAddress) =>
        AuthorityProofFor(AuthorityKey, AccountId, serverPublic, challengeId, jkt, serverAddress);

    /// <summary>The proof of holding an authority key; the recovery key signs in with its own authority key.</summary>
    public static byte[] AuthorityProofFor(ReadOnlySpan<byte> authorityKey, ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> serverPublic, ReadOnlySpan<byte> challengeId, ReadOnlySpan<byte> jkt, string serverAddress)
    {
        if (serverPublic.Length != SyncCrypto.KeySize || challengeId.Length != SyncCrypto.IdSize || jkt.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("The authority proof inputs have the wrong length.");
        }

        if (string.IsNullOrEmpty(serverAddress))
        {
            throw new ArgumentException("The authority proof needs the server address.", nameof(serverAddress));
        }

        var shared = SyncCrypto.X25519Agree(authorityKey, serverPublic);
        var prk = SyncCrypto.Extract(Encoding.ASCII.GetBytes("yank-sync/1/authority-proof"), shared);
        var proofKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("authority-proof-key")), SyncCrypto.KeySize);
        var message = SyncCrypto.Frame(
            SyncCrypto.Label("authority-proof"),
            accountId.ToArray(),
            challengeId.ToArray(),
            jkt.ToArray(),
            Encoding.ASCII.GetBytes(serverAddress));
        return HMACSHA256.HashData(proofKey, message);
    }

    public static AccountKeys CreateNew() => FromChain(SyncCrypto.Random(SyncCrypto.SeedSize));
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
