// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;

namespace Yank.Core;

public static class SyncDPoP
{
    public const int MaxHeaderBytes = 8 * 1024;
    public const int MinJtiBytes = 16;
    public const int MaxJtiCharacters = 64;

    public static string JwkJson(ReadOnlySpan<byte> x, ReadOnlySpan<byte> y)
    {
        if (x.Length != SyncCrypto.KeySize || y.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("A device key coordinate is 32 bytes.");
        }

        return "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"" + SyncCrypto.Base64Url(x) + "\",\"y\":\"" + SyncCrypto.Base64Url(y) + "\"}";
    }

    public static byte[] Thumbprint(ReadOnlySpan<byte> x, ReadOnlySpan<byte> y) =>
        SyncCrypto.Sha256(Encoding.UTF8.GetBytes(JwkJson(x, y)));

    public static string Ath(string accessToken)
    {
        RequirePrintableToken(accessToken);
        return SyncCrypto.Base64Url(SyncCrypto.Sha256(Encoding.ASCII.GetBytes(accessToken)));
    }

    public static string Proof(IDeviceKey key, string method, string htu, long iat, ReadOnlySpan<byte> jti, string? accessToken, string? nonce)
    {
        var jtiText = SyncCrypto.Base64Url(jti);
        if (jti.Length < MinJtiBytes || jtiText.Length > MaxJtiCharacters || iat < 0)
        {
            throw new ArgumentException("The DPoP proof id or time is not valid.");
        }

        if (method.Length == 0 || method.Any(static c => c is < 'A' or > 'Z'))
        {
            throw new ArgumentException("The DPoP method must be uppercase.");
        }

        RequireJsonText(htu, "The request address");
        var header = "{\"typ\":\"dpop+jwt\",\"alg\":\"ES256\",\"jwk\":" + JwkJson(key.X, key.Y) + "}";
        var payload = "{\"jti\":\"" + jtiText + "\",\"htm\":\"" + method + "\",\"htu\":\"" + htu + "\",\"iat\":" + iat.ToString(System.Globalization.CultureInfo.InvariantCulture);
        if (accessToken is not null)
        {
            payload += ",\"ath\":\"" + Ath(accessToken) + "\"";
        }

        if (nonce is not null)
        {
            RequireJsonText(nonce, "The DPoP nonce");
            payload += ",\"nonce\":\"" + nonce + "\"";
        }

        payload += "}";
        var signingInput = SyncCrypto.Base64Url(Encoding.UTF8.GetBytes(header)) + "." + SyncCrypto.Base64Url(Encoding.UTF8.GetBytes(payload));
        var signature = key.Sign(Encoding.ASCII.GetBytes(signingInput));
        if (signature.Length != 64)
        {
            throw new CryptographicException("The device key signature was not 64 bytes.");
        }

        var compact = signingInput + "." + SyncCrypto.Base64Url(signature);
        if (Encoding.UTF8.GetByteCount(compact) > MaxHeaderBytes)
        {
            throw new CryptographicException("The DPoP proof is larger than 8 KiB.");
        }

        return compact;
    }

    private static void RequirePrintableToken(string accessToken)
    {
        if (accessToken.Length == 0 || accessToken.Any(static c => c is < (char)0x21 or > (char)0x7e))
        {
            throw new ArgumentException("The access token is not printable ASCII.", nameof(accessToken));
        }
    }

    private static void RequireJsonText(string text, string name)
    {
        if (text.Length == 0)
        {
            throw new ArgumentException(name + " is empty.");
        }

        foreach (var b in Encoding.UTF8.GetBytes(text))
        {
            if (b < 0x20 || b == '"' || b == '\\' || b == 0x7f)
            {
                throw new ArgumentException(name + " cannot be written as a JSON string.");
            }
        }
    }
}

public static class SyncForm
{
    public const string ContentType = "application/x-www-form-urlencoded";

    public static byte[] Body(params (string Name, string Value)[] fields)
    {
        using var stream = new MemoryStream();
        for (var index = 0; index < fields.Length; index++)
        {
            if (index > 0)
            {
                stream.WriteByte((byte)'&');
            }

            Append(stream, fields[index].Name);
            stream.WriteByte((byte)'=');
            Append(stream, fields[index].Value);
        }

        return stream.ToArray();
    }

    private static void Append(MemoryStream stream, string text)
    {
        foreach (var b in Encoding.UTF8.GetBytes(text))
        {
            if (IsUnreserved(b))
            {
                stream.WriteByte(b);
                continue;
            }

            stream.WriteByte((byte)'%');
            stream.WriteByte(Hex(b >> 4));
            stream.WriteByte(Hex(b & 0x0f));
        }
    }

    private static bool IsUnreserved(byte value) =>
        value == (byte)'-' || value == (byte)'.' || value == (byte)'_' || value == (byte)'~'
        || value is >= (byte)'0' and <= (byte)'9'
        || value is >= (byte)'A' and <= (byte)'Z'
        || value is >= (byte)'a' and <= (byte)'z';

    private static byte Hex(int nibble) => (byte)(nibble < 10 ? nibble + '0' : nibble - 10 + 'A');
}
