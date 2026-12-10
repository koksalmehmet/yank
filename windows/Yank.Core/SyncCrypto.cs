// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;
using Org.BouncyCastle.Crypto.Agreement;
using Org.BouncyCastle.Crypto.Parameters;

namespace Yank.Core;

/// <summary>
/// The protocol's KEM is X25519 (suite 0x0020). .NET has no X25519 type, so agreement goes through BouncyCastle; HKDF and AES-GCM stay on the platform.
/// </summary>
public static class SyncCrypto
{
    public const byte Version = 0x01;
    public const int GcmNonceSize = 12;
    public const int GcmTagSize = 16;
    public const int X25519Size = 32;
    public const int SeedSize = 20;
    public const int IdSize = 16;
    public const int KeySize = 32;
    public const int RecordOkmSize = 44;
    public const int FileChunkSize = 1 << 20;

    public const int SealedChunkSize = FileChunkSize + GcmTagSize;
    public const int PairingWindowSeconds = 600;
    public const int PairingCommitmentBytes = 13;
    public const byte HpkeModeBase = 0x00;
    public const byte HpkeModeAuth = 0x02;
    public const int PaddingStep = 256;
    public const int PaddingLinearMax = 4096;

    public static readonly byte[] KemSuiteId = [0x4b, 0x45, 0x4d, 0x00, 0x20];
    public static readonly byte[] HpkeSuiteId = [0x48, 0x50, 0x4b, 0x45, 0x00, 0x20, 0x00, 0x01, 0x00, 0x02];

    private const string HpkeLabelPrefix = "HPKE-v1";
    private const string CodeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    public static byte[] Label(string purpose) => Encoding.ASCII.GetBytes("yank-sync/1/" + purpose);

    public static byte[] Frame(params byte[][] fields)
    {
        var length = 0;
        foreach (var field in fields)
        {
            length += 4 + field.Length;
        }

        var output = new byte[length];
        var offset = 0;
        foreach (var field in fields)
        {
            BinaryPrimitives.WriteUInt32BigEndian(output.AsSpan(offset, 4), (uint)field.Length);
            field.CopyTo(output.AsSpan(offset + 4));
            offset += 4 + field.Length;
        }

        return output;
    }

    public static byte[] U64(ulong value)
    {
        var bytes = new byte[8];
        BinaryPrimitives.WriteUInt64BigEndian(bytes, value);
        return bytes;
    }

    public static byte[] Concat(params byte[][] parts)
    {
        var length = 0;
        foreach (var part in parts)
        {
            length += part.Length;
        }

        var output = new byte[length];
        var offset = 0;
        foreach (var part in parts)
        {
            part.CopyTo(output.AsSpan(offset));
            offset += part.Length;
        }

        return output;
    }

    public static byte[] Sha256(ReadOnlySpan<byte> data) => SHA256.HashData(data);

    public static byte[] Extract(ReadOnlySpan<byte> salt, ReadOnlySpan<byte> ikm) =>
        HKDF.Extract(HashAlgorithmName.SHA256, ikm.ToArray(), salt.ToArray());

    public static byte[] Expand(ReadOnlySpan<byte> prk, ReadOnlySpan<byte> info, int length) =>
        HKDF.Expand(HashAlgorithmName.SHA256, prk.ToArray(), length, info.ToArray());

    public static byte[] GcmSeal(ReadOnlySpan<byte> key, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> aad)
    {
        var ciphertext = new byte[plaintext.Length];
        var tag = new byte[GcmTagSize];
        using var aes = new AesGcm(key, GcmTagSize);
        aes.Encrypt(nonce, plaintext, ciphertext, tag, aad);
        return Concat(ciphertext, tag);
    }

    public static byte[] GcmOpen(ReadOnlySpan<byte> key, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> sealedBytes, ReadOnlySpan<byte> aad)
    {
        if (sealedBytes.Length < GcmTagSize)
        {
            throw new CryptographicException("AES-GCM message is shorter than its tag.");
        }

        var cipherLength = sealedBytes.Length - GcmTagSize;
        var plaintext = new byte[cipherLength];
        using var aes = new AesGcm(key, GcmTagSize);
        aes.Decrypt(nonce, sealedBytes[..cipherLength], sealedBytes[cipherLength..], plaintext, aad);
        return plaintext;
    }

    public static byte[] Random(int length)
    {
        var bytes = new byte[length];
        RandomNumberGenerator.Fill(bytes);
        return bytes;
    }

    public static byte[] X25519Public(ReadOnlySpan<byte> scalar)
    {
        var priv = Private(scalar);
        return priv.GeneratePublicKey().GetEncoded();
    }

    public static byte[] X25519Agree(ReadOnlySpan<byte> scalar, ReadOnlySpan<byte> peerPublic)
    {
        if (peerPublic.Length != X25519Size || AllZero(peerPublic))
        {
            throw new CryptographicException("X25519 public key is not usable.");
        }

        var agreement = new X25519Agreement();
        agreement.Init(Private(scalar));
        var secret = new byte[agreement.AgreementSize];
        agreement.CalculateAgreement(new X25519PublicKeyParameters(peerPublic.ToArray(), 0), secret, 0);
        if (AllZero(secret))
        {
            throw new CryptographicException("X25519 shared secret is all zeros.");
        }

        return secret;
    }

    public static byte[] LabeledExtract(ReadOnlySpan<byte> suiteId, ReadOnlySpan<byte> salt, string label, ReadOnlySpan<byte> ikm)
    {
        var labeled = Concat(Encoding.ASCII.GetBytes(HpkeLabelPrefix), suiteId.ToArray(), Encoding.ASCII.GetBytes(label), ikm.ToArray());
        try
        {
            return Extract(salt, labeled);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(labeled);
        }
    }

    public static byte[] LabeledExpand(ReadOnlySpan<byte> suiteId, ReadOnlySpan<byte> prk, string label, ReadOnlySpan<byte> info, int length)
    {
        var lengthBytes = new byte[2];
        BinaryPrimitives.WriteUInt16BigEndian(lengthBytes, (ushort)length);
        var labeled = Concat(lengthBytes, Encoding.ASCII.GetBytes(HpkeLabelPrefix), suiteId.ToArray(), Encoding.ASCII.GetBytes(label), info.ToArray());
        return Expand(prk, labeled, length);
    }

    public static (byte[] EaePrk, byte[] SharedSecret) KemExtractAndExpand(ReadOnlySpan<byte> dh, ReadOnlySpan<byte> kemContext)
    {
        var eae = LabeledExtract(KemSuiteId, ReadOnlySpan<byte>.Empty, "eae_prk", dh);
        var shared = LabeledExpand(KemSuiteId, eae, "shared_secret", kemContext, KeySize);
        return (eae, shared);
    }

    public static HpkeSchedule Schedule(byte mode, ReadOnlySpan<byte> sharedSecret, ReadOnlySpan<byte> info) =>
        Schedule(HpkeSuiteId, mode, sharedSecret, info);

    public static HpkeSchedule Schedule(ReadOnlySpan<byte> suiteId, byte mode, ReadOnlySpan<byte> sharedSecret, ReadOnlySpan<byte> info)
    {
        var suite = suiteId.ToArray();
        var pskIdHash = LabeledExtract(suite, ReadOnlySpan<byte>.Empty, "psk_id_hash", ReadOnlySpan<byte>.Empty);
        var infoHash = LabeledExtract(suite, ReadOnlySpan<byte>.Empty, "info_hash", info);
        var context = Concat([mode], pskIdHash, infoHash);
        var secret = LabeledExtract(suite, sharedSecret, "secret", ReadOnlySpan<byte>.Empty);
        byte[]? key = null;
        byte[]? nonce = null;
        byte[]? exporter = null;
        var published = false;
        try
        {
            key = LabeledExpand(suite, secret, "key", context, KeySize);
            nonce = LabeledExpand(suite, secret, "base_nonce", context, GcmNonceSize);
            exporter = LabeledExpand(suite, secret, "exp", context, KeySize);
            published = true;
            return new HpkeSchedule(pskIdHash, infoHash, context, key, nonce, exporter);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(secret);
            if (!published)
            {
                if (key is not null)
                {
                    CryptographicOperations.ZeroMemory(key);
                }

                if (nonce is not null)
                {
                    CryptographicOperations.ZeroMemory(nonce);
                }

                if (exporter is not null)
                {
                    CryptographicOperations.ZeroMemory(exporter);
                }
            }
        }
    }

    public static byte[] HpkeExport(ReadOnlySpan<byte> suiteId, ReadOnlySpan<byte> exporterSecret, ReadOnlySpan<byte> context, int length) =>
        LabeledExpand(suiteId, exporterSecret, "sec", context, length);

    public static (byte[] Encapsulated, byte[] Exporter) HpkeAuthExport(ReadOnlySpan<byte> recipientPublic, ReadOnlySpan<byte> senderPrivate, ReadOnlySpan<byte> ephemeralPrivate, ReadOnlySpan<byte> info, ReadOnlySpan<byte> exportContext)
    {
        var encapsulated = X25519Public(ephemeralPrivate);
        byte[]? dhE = null;
        byte[]? dhS = null;
        byte[]? dh = null;
        byte[]? eae = null;
        byte[]? shared = null;
        HpkeSchedule schedule = default;
        var haveSchedule = false;
        try
        {
            dhE = X25519Agree(ephemeralPrivate, recipientPublic);
            dhS = X25519Agree(senderPrivate, recipientPublic);
            dh = Concat(dhE, dhS);
            var senderPublic = X25519Public(senderPrivate);
            var kemContext = Concat(encapsulated, recipientPublic.ToArray(), senderPublic);
            var extracted = KemExtractAndExpand(dh, kemContext);
            eae = extracted.EaePrk;
            shared = extracted.SharedSecret;
            schedule = Schedule(HpkeModeAuth, shared, info);
            haveSchedule = true;
            return (encapsulated, HpkeExport(HpkeSuiteId, schedule.ExporterSecret, exportContext, KeySize));
        }
        finally
        {
            Wipe(dhE);
            Wipe(dhS);
            Wipe(dh);
            Wipe(eae);
            Wipe(shared);
            if (haveSchedule)
            {
                Wipe(schedule.Key);
                Wipe(schedule.BaseNonce);
                Wipe(schedule.ExporterSecret);
            }
        }
    }

    public static byte[] HpkeAuthExporter(ReadOnlySpan<byte> recipientPrivate, ReadOnlySpan<byte> recipientPublic, ReadOnlySpan<byte> senderPublic, ReadOnlySpan<byte> encapsulated, ReadOnlySpan<byte> info, ReadOnlySpan<byte> exportContext)
    {
        if (encapsulated.Length != X25519Size)
        {
            throw new CryptographicException("HPKE encapsulated key has the wrong length.");
        }

        byte[]? dhE = null;
        byte[]? dhS = null;
        byte[]? dh = null;
        byte[]? eae = null;
        byte[]? shared = null;
        HpkeSchedule schedule = default;
        var haveSchedule = false;
        try
        {
            dhE = X25519Agree(recipientPrivate, encapsulated);
            dhS = X25519Agree(recipientPrivate, senderPublic);
            dh = Concat(dhE, dhS);
            var kemContext = Concat(encapsulated.ToArray(), recipientPublic.ToArray(), senderPublic.ToArray());
            var extracted = KemExtractAndExpand(dh, kemContext);
            eae = extracted.EaePrk;
            shared = extracted.SharedSecret;
            schedule = Schedule(HpkeModeAuth, shared, info);
            haveSchedule = true;
            return HpkeExport(HpkeSuiteId, schedule.ExporterSecret, exportContext, KeySize);
        }
        finally
        {
            Wipe(dhE);
            Wipe(dhS);
            Wipe(dh);
            Wipe(eae);
            Wipe(shared);
            if (haveSchedule)
            {
                Wipe(schedule.Key);
                Wipe(schedule.BaseNonce);
                Wipe(schedule.ExporterSecret);
            }
        }
    }

    public static byte[] HpkeSeal(byte mode, ReadOnlySpan<byte> recipientPublic, ReadOnlySpan<byte> senderPrivate, ReadOnlySpan<byte> ephemeralPrivate, ReadOnlySpan<byte> info, ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> aad)
    {
        var enc = X25519Public(ephemeralPrivate);
        byte[]? dhE = null;
        byte[]? dhS = null;
        byte[]? dh = null;
        byte[]? eae = null;
        byte[]? shared = null;
        HpkeSchedule schedule = default;
        var haveSchedule = false;
        try
        {
            if (mode == HpkeModeAuth)
            {
                dhE = X25519Agree(ephemeralPrivate, recipientPublic);
                dhS = X25519Agree(senderPrivate, recipientPublic);
                dh = Concat(dhE, dhS);
            }
            else
            {
                dh = X25519Agree(ephemeralPrivate, recipientPublic);
            }

            var senderPublic = mode == HpkeModeAuth ? X25519Public(senderPrivate) : [];
            var kemContext = mode == HpkeModeAuth
                ? Concat(enc, recipientPublic.ToArray(), senderPublic)
                : Concat(enc, recipientPublic.ToArray());
            var extracted = KemExtractAndExpand(dh, kemContext);
            eae = extracted.EaePrk;
            shared = extracted.SharedSecret;
            schedule = Schedule(mode, shared, info);
            haveSchedule = true;
            return Concat(enc, GcmSeal(schedule.Key, schedule.BaseNonce, plaintext, aad));
        }
        finally
        {
            Wipe(dhE);
            Wipe(dhS);
            Wipe(dh);
            Wipe(eae);
            Wipe(shared);
            if (haveSchedule)
            {
                Wipe(schedule.Key);
                Wipe(schedule.BaseNonce);
                Wipe(schedule.ExporterSecret);
            }
        }
    }

    public static byte[] HpkeOpen(byte mode, ReadOnlySpan<byte> recipientPrivate, ReadOnlySpan<byte> recipientPublic, ReadOnlySpan<byte> senderPublic, ReadOnlySpan<byte> encapsulated, ReadOnlySpan<byte> ciphertext, ReadOnlySpan<byte> info, ReadOnlySpan<byte> aad)
    {
        if (encapsulated.Length != X25519Size)
        {
            throw new CryptographicException("HPKE encapsulated key has the wrong length.");
        }

        byte[]? dhE = null;
        byte[]? dhS = null;
        byte[]? dh = null;
        byte[]? eae = null;
        byte[]? shared = null;
        HpkeSchedule schedule = default;
        var haveSchedule = false;
        try
        {
            if (mode == HpkeModeAuth)
            {
                dhE = X25519Agree(recipientPrivate, encapsulated);
                dhS = X25519Agree(recipientPrivate, senderPublic);
                dh = Concat(dhE, dhS);
            }
            else
            {
                dh = X25519Agree(recipientPrivate, encapsulated);
            }

            var kemContext = mode == HpkeModeAuth
                ? Concat(encapsulated.ToArray(), recipientPublic.ToArray(), senderPublic.ToArray())
                : Concat(encapsulated.ToArray(), recipientPublic.ToArray());
            var extracted = KemExtractAndExpand(dh, kemContext);
            eae = extracted.EaePrk;
            shared = extracted.SharedSecret;
            schedule = Schedule(mode, shared, info);
            haveSchedule = true;
            return GcmOpen(schedule.Key, schedule.BaseNonce, ciphertext, aad);
        }
        finally
        {
            Wipe(dhE);
            Wipe(dhS);
            Wipe(dh);
            Wipe(eae);
            Wipe(shared);
            if (haveSchedule)
            {
                Wipe(schedule.Key);
                Wipe(schedule.BaseNonce);
                Wipe(schedule.ExporterSecret);
            }
        }
    }

    private static void Wipe(byte[]? bytes)
    {
        if (bytes is not null)
        {
            CryptographicOperations.ZeroMemory(bytes);
        }
    }

    public static int PaddedLength(int jsonLength)
    {
        var n = 4 + jsonLength;
        var step = PaddingStep;
        if (n > PaddingLinearMax)
        {
            var k = 0;
            while (1 << (k + 1) <= n)
            {
                k++;
            }

            step = 1 << (k - 3);
        }

        return (n + step - 1) / step * step;
    }

    public static byte[] Pad(ReadOnlySpan<byte> json)
    {
        var paddedLength = PaddedLength(json.Length);
        var output = new byte[paddedLength];
        BinaryPrimitives.WriteUInt32BigEndian(output.AsSpan(0, 4), (uint)json.Length);
        json.CopyTo(output.AsSpan(4));
        return output;
    }

    public static bool TryUnpad(ReadOnlySpan<byte> padded, out byte[] json)
    {
        json = [];
        if (padded.Length < 4)
        {
            return false;
        }

        var n = (int)BinaryPrimitives.ReadUInt32BigEndian(padded[..4]);
        if (n > padded.Length - 4 || PaddedLength(n) != padded.Length)
        {
            return false;
        }

        for (var i = 4 + n; i < padded.Length; i++)
        {
            if (padded[i] != 0)
            {
                return false;
            }
        }

        json = padded.Slice(4, n).ToArray();
        return true;
    }

    public static byte[] ChunkNonce(long index, bool final)
    {
        var nonce = new byte[GcmNonceSize];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(3, 8), (ulong)index);
        if (final)
        {
            nonce[GcmNonceSize - 1] = 1;
        }

        return nonce;
    }

    public static long FileChunkCount(long length) =>
        length == 0 ? 1 : (length - 1) / FileChunkSize + 1;

    public static long FileSealedSize(long plaintextLength) =>
        1 + FileChunkCount(plaintextLength) * GcmTagSize + plaintextLength;

    public static byte[] InboxAttachmentId(ReadOnlySpan<byte> itemId, int index)
    {
        if (itemId.Length != IdSize || index < 0)
        {
            throw new ArgumentException("Inbox attachment ID requires a 16-byte item ID and non-negative index.");
        }

        var input = Frame(Label("inbox-attachment"), itemId.ToArray(), U64((ulong)index));
        return Sha256(input)[..IdSize];
    }

    public static string BitsToChars(ReadOnlySpan<byte> data, int count)
    {
        var chars = new char[count];
        for (var i = 0; i < count; i++)
        {
            var value = 0;
            for (var j = 0; j < 5; j++)
            {
                var bit = i * 5 + j;
                value = (value << 1) | ((data[bit / 8] >> (7 - bit % 8)) & 1);
            }

            chars[i] = CodeAlphabet[value];
        }

        return new string(chars);
    }

    public static byte[] CharsToBits(string text)
    {
        var output = new List<byte>();
        var nbits = 0;
        foreach (var raw in text.ToUpperInvariant())
        {
            var symbol = raw switch
            {
                ' ' or '-' => '\0',
                'O' => '0',
                'I' or 'L' => '1',
                _ => raw,
            };
            if (symbol == '\0')
            {
                continue;
            }

            var value = CodeAlphabet.IndexOf(symbol);
            if (value < 0)
            {
                throw new FormatException($"Code contains '{raw}', which is not in the alphabet.");
            }

            for (var j = 4; j >= 0; j--)
            {
                if (nbits % 8 == 0)
                {
                    output.Add(0);
                }

                output[nbits / 8] |= (byte)(((value >> j) & 1) << (7 - nbits % 8));
                nbits++;
            }
        }

        return [.. output];
    }

    public static string Group4(string text)
    {
        var parts = new List<string>();
        for (var i = 0; i < text.Length; i += 4)
        {
            parts.Add(text.Substring(i, Math.Min(4, text.Length - i)));
        }

        return string.Join('-', parts);
    }

    public static string Hex(ReadOnlySpan<byte> data) => Convert.ToHexString(data).ToLowerInvariant();

    public static byte[] FromHex(string hex)
    {
        try
        {
            return Convert.FromHexString(hex);
        }
        catch (FormatException ex)
        {
            throw new FormatException($"'{hex}' is not hex.", ex);
        }
    }

    public static string Base64Url(ReadOnlySpan<byte> data) =>
        Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[] FromBase64Url(string text)
    {
        var padded = text.Replace('-', '+').Replace('_', '/');
        switch (padded.Length % 4)
        {
            case 2: padded += "=="; break;
            case 3: padded += "="; break;
            case 1: throw new FormatException("Base64url length is not valid.");
        }

        try
        {
            return Convert.FromBase64String(padded);
        }
        catch (FormatException ex)
        {
            throw new FormatException("Base64url value is not valid.", ex);
        }
    }

    public static bool FixedTimeEquals(ReadOnlySpan<byte> left, ReadOnlySpan<byte> right) =>
        CryptographicOperations.FixedTimeEquals(left, right);

    public static char CodeCharacter(byte value)
    {
        if (value >= CodeAlphabet.Length)
        {
            throw new FormatException("That code character is outside the alphabet.");
        }

        return CodeAlphabet[value];
    }

    private static X25519PrivateKeyParameters Private(ReadOnlySpan<byte> scalar)
    {
        if (scalar.Length != X25519Size)
        {
            throw new CryptographicException("X25519 scalar must be 32 bytes.");
        }

        return new X25519PrivateKeyParameters(scalar.ToArray(), 0);
    }

    private static bool AllZero(ReadOnlySpan<byte> data)
    {
        foreach (var b in data)
        {
            if (b != 0)
            {
                return false;
            }
        }

        return true;
    }
}

public readonly record struct HpkeSchedule(
    byte[] PskIdHash,
    byte[] InfoHash,
    byte[] Context,
    byte[] Key,
    byte[] BaseNonce,
    byte[] ExporterSecret);
