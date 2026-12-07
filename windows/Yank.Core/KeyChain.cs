// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Buffers.Binary;

namespace Yank.Core;

/// <summary>A device's long-term key pair for receiving a new account key.</summary>
public sealed record DeviceWrapKeys(byte[] PrivateKey, byte[] PublicKey);

/// <summary>What the recovery key gives: the handle the server files the blob under, the key pair every rotation seals the new chain to, and the key pair that proves the right to sign in with it.</summary>
public sealed class RecoveryKeys
{
    public required byte[] Handle { get; init; }
    public required byte[] SealPrivate { get; init; }
    public required byte[] SealPublic { get; init; }
    public required byte[] AuthorityKey { get; init; }
    public required byte[] AuthorityPublic { get; init; }
}

/// <summary>The byte formats of draft 14 key chains: device wrap keys and macs, key wraps and the recovery data.</summary>
public static class KeyChain
{
    public const int RecoveryHandleSize = 16;
    public const string AppKind = "app";
    private const int EpochSize = 4;
    private const int WrapFields = 2;

    public static DeviceWrapKeys WrapKeysOf(ReadOnlySpan<byte> secret)
    {
        if (secret.Length != SyncCrypto.SeedSize)
        {
            throw new ArgumentException("A wrap secret is 20 bytes.", nameof(secret));
        }

        var prk = SyncCrypto.Extract(SyncCrypto.Label("device-wrap"), secret);
        var privateKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("device-wrap-key")), SyncCrypto.KeySize);
        return new DeviceWrapKeys(privateKey, SyncCrypto.X25519Public(privateKey));
    }

    /// <summary>Names a device in the encrypted device list without telling the server anything.</summary>
    public static byte[] DeviceRef(ReadOnlySpan<byte> deviceId) =>
        SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("device-ref"), deviceId.ToArray()));

    /// <summary>The mac with which a device vouches for another device's wrap key. The server never holds the data key.</summary>
    public static byte[] DeviceMac(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> thumbprint, ReadOnlySpan<byte> wrapKey, string name, string kind) =>
        HMACSHA256.HashData(
            dataKey,
            SyncCrypto.Frame(
                SyncCrypto.Label("device-mac"),
                accountId.ToArray(),
                thumbprint.ToArray(),
                wrapKey.ToArray(),
                System.Text.Encoding.UTF8.GetBytes(name),
                System.Text.Encoding.UTF8.GetBytes(kind)));

    /// <summary>The whole chain of epoch <paramref name="epoch"/> sealed to one device by the device that rotated the key.</summary>
    public static byte[] SealWrap(ReadOnlySpan<byte> chain, int epoch, ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> recipient, DeviceWrapKeys sender)
    {
        if (chain.Length != SyncCrypto.SeedSize * (epoch + 1) || !AccountKeys.IsChainSize(chain.Length))
        {
            throw new ArgumentException("The chain does not match the epoch.", nameof(chain));
        }

        var info = WrapInfo(accountId, epoch, recipient, sender.PublicKey);
        var plaintext = SyncCrypto.Frame(EpochBytes(epoch), chain.ToArray());
        return SyncCrypto.HpkeSeal(SyncCrypto.HpkeModeAuth, recipient, sender.PrivateKey, SyncCrypto.Random(SyncCrypto.KeySize), info, plaintext, info);
    }

    /// <summary>Opens a wrap and checks that it carries the epoch it names and a chain of exactly that length.</summary>
    public static byte[] OpenWrap(ReadOnlySpan<byte> wrapped, int epoch, ReadOnlySpan<byte> accountId, DeviceWrapKeys recipient, ReadOnlySpan<byte> sender)
    {
        if (epoch < 1 || epoch >= AccountKeys.MaxChainKeys || wrapped.Length <= SyncCrypto.X25519Size)
        {
            throw new CryptographicException("The key wrap has the wrong shape.");
        }

        var info = WrapInfo(accountId, epoch, recipient.PublicKey, sender);
        var plain = SyncCrypto.HpkeOpen(
            SyncCrypto.HpkeModeAuth,
            recipient.PrivateKey,
            recipient.PublicKey,
            sender,
            wrapped[..SyncCrypto.X25519Size],
            wrapped[SyncCrypto.X25519Size..],
            info,
            info);
        var offset = 0;
        var fields = new byte[WrapFields][];
        for (var index = 0; index < WrapFields; index++)
        {
            if (!Pairing.TryTake(plain, ref offset, out fields[index]))
            {
                throw new CryptographicException("The key wrap has the wrong shape.");
            }
        }

        if (offset != plain.Length
            || fields[0].Length != EpochSize
            || BinaryPrimitives.ReadUInt32BigEndian(fields[0]) != (uint)epoch
            || fields[1].Length != SyncCrypto.SeedSize * (epoch + 1))
        {
            throw new CryptographicException("The key wrap does not carry the epoch it names.");
        }

        return fields[1];
    }

    public static RecoveryKeys RecoveryOf(ReadOnlySpan<byte> recovery)
    {
        if (recovery.Length != SyncCrypto.SeedSize)
        {
            throw new ArgumentException("A recovery key is 20 bytes.", nameof(recovery));
        }

        var prk = SyncCrypto.Extract(SyncCrypto.Label("recovery"), recovery);
        var sealPrivate = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("recovery-seal-key")), SyncCrypto.KeySize);
        var authority = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("recovery-authority-key")), SyncCrypto.KeySize);
        return new RecoveryKeys
        {
            Handle = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("recovery-handle")), RecoveryHandleSize),
            SealPrivate = sealPrivate,
            SealPublic = SyncCrypto.X25519Public(sealPrivate),
            AuthorityKey = authority,
            AuthorityPublic = SyncCrypto.X25519Public(authority),
        };
    }

    /// <summary>The mac with which a device vouches for the recovery data it stores, so the server cannot swap the seal key.</summary>
    public static byte[] RecoveryMac(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> accountId, ReadOnlySpan<byte> handle, ReadOnlySpan<byte> authorityPublic, ReadOnlySpan<byte> sealPublic) =>
        HMACSHA256.HashData(
            dataKey,
            SyncCrypto.Frame(SyncCrypto.Label("recovery-mac"), accountId.ToArray(), handle.ToArray(), authorityPublic.ToArray(), sealPublic.ToArray()));

    /// <summary>The chain sealed to the recovery seal key: the sender public key, then the HPKE encapsulated key and ciphertext. Every blob has a fresh sender key.</summary>
    public static byte[] SealRecoveryBlob(ReadOnlySpan<byte> chain, ReadOnlySpan<byte> handle, ReadOnlySpan<byte> sealPublic)
    {
        if (!AccountKeys.IsChainSize(chain.Length))
        {
            throw new ArgumentException("A key chain is 20 to 320 bytes in steps of 20.", nameof(chain));
        }

        var senderPrivate = SyncCrypto.Random(SyncCrypto.KeySize);
        var info = SyncCrypto.Frame(SyncCrypto.Label("recovery-blob"), handle.ToArray());
        var sealedChain = SyncCrypto.HpkeSeal(SyncCrypto.HpkeModeAuth, sealPublic, senderPrivate, SyncCrypto.Random(SyncCrypto.KeySize), info, chain, info);
        return SyncCrypto.Concat(SyncCrypto.X25519Public(senderPrivate), sealedChain);
    }

    public static byte[] OpenRecoveryBlob(ReadOnlySpan<byte> blob, RecoveryKeys keys)
    {
        if (blob.Length <= SyncCrypto.X25519Size + SyncCrypto.X25519Size)
        {
            throw new CryptographicException("The recovery blob has the wrong shape.");
        }

        var info = SyncCrypto.Frame(SyncCrypto.Label("recovery-blob"), keys.Handle);
        var rest = blob[SyncCrypto.X25519Size..];
        var chain = SyncCrypto.HpkeOpen(
            SyncCrypto.HpkeModeAuth,
            keys.SealPrivate,
            keys.SealPublic,
            blob[..SyncCrypto.X25519Size],
            rest[..SyncCrypto.X25519Size],
            rest[SyncCrypto.X25519Size..],
            info,
            info);
        if (!AccountKeys.IsChainSize(chain.Length))
        {
            throw new CryptographicException("The recovery blob holds an invalid key chain.");
        }

        return chain;
    }

    /// <summary>The recovery key as the person sees it: eight groups of four characters with a check group.</summary>
    public static string FormatRecovery(ReadOnlySpan<byte> recovery)
    {
        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("recovery-check"), recovery.ToArray()));
        return SyncCrypto.Group4(SyncCrypto.BitsToChars(recovery, 32) + SyncCrypto.BitsToChars(check, 4));
    }

    public static byte[] ParseRecovery(string text)
    {
        var bits = SyncCrypto.CharsToBits(text);
        if (bits.Length < SyncCrypto.SeedSize)
        {
            throw new FormatException("That recovery key is too short.");
        }

        var recovery = bits[..SyncCrypto.SeedSize];
        if (!string.Equals(Normalize(FormatRecovery(recovery)), Normalize(text), StringComparison.Ordinal))
        {
            throw new FormatException("That recovery key does not match its check characters.");
        }

        return recovery;
    }

    private static byte[] WrapInfo(ReadOnlySpan<byte> accountId, int epoch, ReadOnlySpan<byte> recipient, ReadOnlySpan<byte> sender) =>
        SyncCrypto.Frame(SyncCrypto.Label("key-wrap"), accountId.ToArray(), EpochBytes(epoch), recipient.ToArray(), sender.ToArray());

    private static byte[] EpochBytes(int epoch)
    {
        var bytes = new byte[EpochSize];
        BinaryPrimitives.WriteUInt32BigEndian(bytes, (uint)epoch);
        return bytes;
    }

    private static string Normalize(string text) => text
        .Replace("-", "", StringComparison.Ordinal)
        .Replace(" ", "", StringComparison.Ordinal)
        .ToUpperInvariant()
        .Replace('O', '0')
        .Replace('I', '1')
        .Replace('L', '1');
}
