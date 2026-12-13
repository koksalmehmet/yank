// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;
using System.Text.Json;

namespace Yank.Core;

/// <summary>A link Yank opens: from a QR code, a copied link or a shared one.</summary>
public abstract record SyncLink;

/// <summary><c>&lt;server address&gt;/pair#&lt;code&gt;</c>: an existing device offers this one a place in its account.</summary>
public sealed record PairingLink(string ServerAddress, string Code) : SyncLink;

/// <summary>The note a saved recovery key leaves on the clipboard: the server it belongs to, then the key.</summary>
public sealed record RecoveryNote(string ServerAddress, string Key);

/// <summary><c>&lt;server address&gt;/invite#&lt;payload&gt;</c>: a single-use link that sets up the first device of a server.</summary>
public sealed record InviteLink(string ServerAddress, string Token, string? WebClientAddress, IReadOnlyList<SyncRequestHeader> Headers) : SyncLink
{
    public string? Network { get; init; }
}

public static class SyncLinks
{
    private const string PairPath = "/pair";
    private const string InvitePath = "/invite";
    private const string LegacyPairingPrefix = "yank-pair:";
    private const string RecoveryNotePrefix = "Yank recovery key for ";
    private const int InviteVersion = 1;
    private const string DefaultHttpsSuffix = ":443";
    private const string DefaultHttpSuffix = ":80";

    /// <summary>The text the QR code and the copied link carry. The code stays after the <c>#</c>, so no server sees it.</summary>
    public static string PairingLinkFor(string serverAddress, string code) =>
        ShortAddress(ServerAddress.Canonical(serverAddress)) + PairPath + "#" + code.Replace("-", "", StringComparison.Ordinal);

    /// <summary>The text a copied recovery key carries, so pasting it later needs no server address typed.</summary>
    public static string RecoveryNoteFor(string serverAddress, string key) =>
        RecoveryNotePrefix + ShortAddress(ServerAddress.Canonical(serverAddress)) + "\n" + key;

    /// <summary>The server and key a pasted recovery note holds, or null when the text is not one.</summary>
    public static RecoveryNote? ParseRecoveryNote(string raw)
    {
        var lines = raw.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (lines.Length < 2 || !lines[0].StartsWith(RecoveryNotePrefix, StringComparison.Ordinal))
        {
            return null;
        }

        try
        {
            return new RecoveryNote(ServerAddress.Canonical(lines[0][RecoveryNotePrefix.Length..].Trim()), string.Join(' ', lines[1..]));
        }
        catch (FormatException)
        {
            return null;
        }
    }

    /// <summary>The link the text holds, or null when it is not one Yank understands.</summary>
    public static SyncLink? Parse(string raw)
    {
        var text = raw.Trim();
        if (text.StartsWith(LegacyPairingPrefix, StringComparison.Ordinal))
        {
            var rest = text[LegacyPairingPrefix.Length..];
            var legacyHash = rest.IndexOf('#', StringComparison.Ordinal);
            return legacyHash > 0 ? ParsePairing(rest[..legacyHash], rest[(legacyHash + 1)..]) : null;
        }

        var hash = text.IndexOf('#', StringComparison.Ordinal);
        if (hash <= 0)
        {
            return null;
        }

        var head = text[..hash];
        var fragment = text[(hash + 1)..];
        if (head.EndsWith(PairPath, StringComparison.Ordinal))
        {
            return ParsePairing(head[..^PairPath.Length], fragment);
        }

        return head.EndsWith(InvitePath, StringComparison.Ordinal) ? ParseInvite(head[..^InvitePath.Length], fragment) : null;
    }

    private static PairingLink? ParsePairing(string rawAddress, string rawCode)
    {
        if (rawCode.Length == 0 || rawCode.Any(static c => char.IsWhiteSpace(c) || c == '-'))
        {
            return null;
        }

        try
        {
            var address = ServerAddress.Canonical(rawAddress);
            var parsed = Pairing.ReadCode(rawCode);
            return new PairingLink(address, Pairing.CodeFor(parsed.Commitment, parsed.Capability));
        }
        catch (FormatException)
        {
            return null;
        }
    }

    private static InviteLink? ParseInvite(string rawAddress, string fragment)
    {
        try
        {
            var address = ServerAddress.Canonical(rawAddress);
            using var document = JsonDocument.Parse(Encoding.UTF8.GetString(SyncCrypto.FromBase64Url(fragment)));
            var payload = document.RootElement;
            if (payload.ValueKind != JsonValueKind.Object
                || !payload.TryGetProperty("v", out var version)
                || version.ValueKind != JsonValueKind.Number
                || !version.TryGetInt32(out var number)
                || number != InviteVersion
                || !payload.TryGetProperty("t", out var tokenElement)
                || tokenElement.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            var token = tokenElement.GetString();
            if (string.IsNullOrEmpty(token) || token.Any(static c => c is < '!' or > '~'))
            {
                return null;
            }

            string? web = null;
            if (payload.TryGetProperty("w", out var webElement) && webElement.ValueKind == JsonValueKind.String)
            {
                web = webElement.GetString();
            }

            var headers = new List<SyncRequestHeader>();
            if (payload.TryGetProperty("h", out var headerElement) && headerElement.ValueKind == JsonValueKind.Object)
            {
                foreach (var header in headerElement.EnumerateObject().OrderBy(static property => property.Name, StringComparer.Ordinal))
                {
                    if (header.Value.ValueKind != JsonValueKind.String)
                    {
                        return null;
                    }

                    headers.Add(new SyncRequestHeader(header.Name, header.Value.GetString() ?? ""));
                }
            }

            string? network = null;
            if (payload.TryGetProperty("n", out var networkElement))
            {
                if (networkElement.ValueKind != JsonValueKind.String
                    || networkElement.GetString() is not ("tailscale" or "netbird" or "cloudflare"))
                {
                    return null;
                }

                network = networkElement.GetString();
            }

            SyncRequestHeader.Validate(headers);
            return new InviteLink(address, token, web, headers) { Network = network };
        }
        catch (Exception ex) when (ex is FormatException or JsonException or ArgumentException)
        {
            return null;
        }
    }

    /// <summary>A canonical address keeps its port; a link drops the one its scheme implies.</summary>
    public static string ShortAddress(string address) => address switch
    {
        _ when address.StartsWith("https://", StringComparison.Ordinal) && address.EndsWith(DefaultHttpsSuffix, StringComparison.Ordinal) => address[..^DefaultHttpsSuffix.Length],
        _ when address.StartsWith("http://", StringComparison.Ordinal) && address.EndsWith(DefaultHttpSuffix, StringComparison.Ordinal) => address[..^DefaultHttpSuffix.Length],
        _ => address,
    };
}
