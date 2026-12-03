// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

public sealed class PairingOffer
{
    public required byte[] PrivateKey { get; init; }
    public required byte[] PublicKey { get; init; }
    public required byte[] Random { get; init; }
    public required byte[] Commitment { get; init; }
    public required string Code { get; init; }
    public required byte Capability { get; init; }
    public required long ExpiresAt { get; init; }
    public required string ServerAddress { get; init; }
}

public sealed class PairingKeys
{
    public required byte[] Id { get; init; }
    public required byte[] RequestKey { get; init; }
    public required byte[] ResponseKey { get; init; }
}

public readonly record struct PairingCode(byte[] Commitment, byte Capability);

public sealed class ApprovedPairingRequest
{
    public required byte[] RequestHash { get; init; }
    public required byte[] RecipientPublicKey { get; init; }
    public required byte[] MlKemPublicKey { get; init; }
    public required byte[] RequestMessage { get; init; }
    public required PairingOffer Offer { get; init; }
}

public static class Pairing
{
    private const int PairingCodeCharacters = 25;
    private const int CommitmentCharacters = 20;
    private const int ConfirmationCharacters = 13;
    private const int ConfirmationDataCharacters = 12;
    private const int ConfirmationBitsLength = 8;
    private const int ClassicalRequestSize = 1 + SyncCrypto.GcmNonceSize + SyncCrypto.X25519Size + SyncCrypto.GcmTagSize;
    private const int HybridRequestPlainSize = 4 + SyncCrypto.X25519Size + 4 + PostQuantum.MlKemPublicSize;
    private const int HybridRequestSize = 1 + SyncCrypto.GcmNonceSize + HybridRequestPlainSize + SyncCrypto.GcmTagSize;
    private const int ClassicalSealedSize = SyncCrypto.X25519Size + 4 + SyncCrypto.SeedSize + 4 + 8 + SyncCrypto.GcmTagSize;
    private const int HybridSeedCiphertextSize = 4 + SyncCrypto.SeedSize + 4 + 8 + SyncCrypto.GcmTagSize;
    private const int HybridSealedSize = SyncCrypto.X25519Size + PostQuantum.MlKemCiphertextSize + HybridSeedCiphertextSize;

    public static PairingOffer CreateOffer(string serverAddress, long nowSeconds)
    {
        var address = ServerAddress.Canonical(serverAddress);
        var secret = SyncCrypto.Random(SyncCrypto.X25519Size);
        var random = SyncCrypto.Random(SyncCrypto.IdSize);
        var publicKey = SyncCrypto.X25519Public(secret);
        var capability = PostQuantum.MlKemWorks ? PostQuantum.HybridCapability : (byte)0;
        var commitment = CommitmentOf(publicKey, random, capability);
        return new PairingOffer
        {
            PrivateKey = secret,
            PublicKey = publicKey,
            Random = random,
            Commitment = commitment,
            Code = CodeFor(commitment, capability),
            Capability = capability,
            ExpiresAt = nowSeconds + SyncCrypto.PairingWindowSeconds,
            ServerAddress = address,
        };
    }

    public static byte[] CommitmentOf(ReadOnlySpan<byte> senderPublic, ReadOnlySpan<byte> random, byte capability)
    {
        var hash = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("pairing-commit"), senderPublic.ToArray(), random.ToArray(), [capability]));
        var commitment = hash[..SyncCrypto.PairingCommitmentBytes];
        commitment[SyncCrypto.PairingCommitmentBytes - 1] &= 0xf0;
        return commitment;
    }

    public static string CodeFor(ReadOnlySpan<byte> commitment, byte capability)
    {
        if (capability > PostQuantum.HybridCapability)
        {
            throw new FormatException("That pairing code has an unknown capability.");
        }

        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("pairing-check"), commitment.ToArray(), [capability]));
        return SyncCrypto.Group4(SyncCrypto.BitsToChars(commitment, CommitmentCharacters) + SyncCrypto.CodeCharacter(capability) + SyncCrypto.BitsToChars(check, 4));
    }

    public static PairingCode ReadCode(string code)
    {
        var compact = code.Replace("-", "", StringComparison.Ordinal).Replace(" ", "", StringComparison.Ordinal);
        if (compact.Length != PairingCodeCharacters)
        {
            throw new FormatException("That pairing code has the wrong length.");
        }

        var capability = CapabilityOf(compact[CommitmentCharacters]);
        var commitment = SyncCrypto.CharsToBits(compact[..CommitmentCharacters]);
        if (commitment.Length < SyncCrypto.PairingCommitmentBytes)
        {
            throw new FormatException("That pairing code is too short.");
        }

        var got = commitment[..SyncCrypto.PairingCommitmentBytes];
        got[SyncCrypto.PairingCommitmentBytes - 1] &= 0xf0;
        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("pairing-check"), got, [capability]));
        var expected = SyncCrypto.Group4(SyncCrypto.BitsToChars(got, CommitmentCharacters) + SyncCrypto.CodeCharacter(capability) + SyncCrypto.BitsToChars(check, 4));
        var normalized = SyncCrypto.Group4(SyncCrypto.BitsToChars(SyncCrypto.CharsToBits(code), PairingCodeCharacters));
        if (!string.Equals(expected, normalized, StringComparison.OrdinalIgnoreCase))
        {
            throw new FormatException("That pairing code does not match its check characters.");
        }

        return new PairingCode(got, capability);
    }

    public static PairingKeys KeysFor(ReadOnlySpan<byte> commitment)
    {
        var prk = SyncCrypto.Extract(SyncCrypto.Label("pairing"), commitment);
        return new PairingKeys
        {
            Id = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-id")), SyncCrypto.IdSize),
            RequestKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-request-key")), SyncCrypto.KeySize),
            ResponseKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-response-key")), SyncCrypto.KeySize),
        };
    }

    public static byte[] SealRequest(PairingKeys keys, string serverAddress, byte[] recipientPublic, byte[] nonce, ReadOnlySpan<byte> mlkemPublic)
    {
        if (mlkemPublic.Length == 0)
        {
            var classicalAad = SyncCrypto.Frame(SyncCrypto.Label("pairing-request"), keys.Id, Encoding(serverAddress));
            return SyncCrypto.Concat([SyncCrypto.Version], nonce, SyncCrypto.GcmSeal(keys.RequestKey, nonce, recipientPublic, classicalAad));
        }

        if (mlkemPublic.Length != PostQuantum.MlKemPublicSize || !PostQuantum.MlKemWorks)
        {
            throw new CryptographicException("ML-KEM-768 is not available.");
        }

        var plaintext = SyncCrypto.Frame(recipientPublic, mlkemPublic.ToArray());
        var aad = SyncCrypto.Frame(SyncCrypto.Label("pairing-request-pq"), keys.Id, Encoding(serverAddress));
        return SyncCrypto.Concat([SyncCrypto.Version], nonce, SyncCrypto.GcmSeal(keys.RequestKey, nonce, plaintext, aad));
    }

    public static string Confirmation(PairingKeys keys, string serverAddress, byte[] recipientPublic, ReadOnlySpan<byte> mlkemPublic)
    {
        var hash = mlkemPublic.Length == 0
            ? SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("pairing-confirm"), keys.Id, Encoding(serverAddress), recipientPublic))
            : SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("pairing-confirm-pq"), keys.Id, Encoding(serverAddress), recipientPublic, mlkemPublic.ToArray()));
        var bits = hash[..ConfirmationBitsLength];
        bits[ConfirmationBitsLength - 1] &= 0xf0;
        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("confirm-check"), bits));
        return SyncCrypto.Group4(SyncCrypto.BitsToChars(bits, ConfirmationDataCharacters) + SyncCrypto.BitsToChars(check, 1));
    }

    public static bool ConfirmationMatches(string shown, PairingKeys keys, string serverAddress, byte[] recipientPublic, ReadOnlySpan<byte> mlkemPublic)
    {
        var compact = shown.Replace("-", "", StringComparison.Ordinal).Replace(" ", "", StringComparison.Ordinal);
        if (compact.Length != ConfirmationCharacters)
        {
            return false;
        }

        var normalized = SyncCrypto.BitsToChars(SyncCrypto.CharsToBits(shown), ConfirmationCharacters);
        return string.Equals(
            Confirmation(keys, serverAddress, recipientPublic, mlkemPublic).Replace("-", "", StringComparison.Ordinal),
            normalized,
            StringComparison.OrdinalIgnoreCase);
    }

    public static bool HasAuthenticatedRequest(IReadOnlyList<byte[]> messages, PairingOffer offer)
    {
        var keys = KeysFor(offer.Commitment);
        foreach (var message in messages)
        {
            if (TryOpenRequest(keys, offer, message, out _, out _))
            {
                return true;
            }
        }

        return false;
    }

    public static ApprovedPairingRequest ApproveRequest(IReadOnlyList<byte[]> messages, string confirmation, PairingOffer offer, long nowSeconds)
    {
        if (nowSeconds >= offer.ExpiresAt)
        {
            throw new InvalidOperationException("That pairing code has expired.");
        }

        ValidateConfirmation(confirmation);
        var keys = KeysFor(offer.Commitment);
        byte[]? selectedMessage = null;
        byte[]? selectedPublic = null;
        byte[]? selectedMlKem = null;
        var sawAuthenticated = false;
        var sawAuthFailure = false;

        foreach (var message in messages)
        {
            if (!TryOpenRequest(keys, offer, message, out var opened, out var authenticationFailed))
            {
                if (authenticationFailed)
                {
                    sawAuthFailure = true;
                }

                continue;
            }

            sawAuthenticated = true;
            if (!ConfirmationMatches(confirmation, keys, offer.ServerAddress, opened.RecipientPublic, opened.MlKemPublic))
            {
                continue;
            }

            if (opened.MlKemPublic.Length != 0 && !PostQuantum.MlKemPublicParses(opened.MlKemPublic))
            {
                throw new CryptographicException("The other device sent a pairing key this device cannot use.");
            }

            if (selectedMessage is not null && !selectedMessage.AsSpan().SequenceEqual(message))
            {
                throw new InvalidOperationException("More than one device matched that confirmation code. Cancel and try a new pairing code.");
            }

            selectedMessage = message;
            selectedPublic = opened.RecipientPublic;
            selectedMlKem = opened.MlKemPublic;
        }

        if (selectedMessage is null || selectedPublic is null || selectedMlKem is null)
        {
            throw new InvalidOperationException(sawAuthFailure && !sawAuthenticated
                ? "The pairing code did not match the other device."
                : "That confirmation code did not match any waiting device.");
        }

        return new ApprovedPairingRequest
        {
            RequestHash = SyncCrypto.Sha256(selectedMessage),
            RecipientPublicKey = selectedPublic,
            MlKemPublicKey = selectedMlKem,
            RequestMessage = selectedMessage,
            Offer = offer,
        };
    }

    public static byte[] SealSeed(ReadOnlySpan<byte> seed, PairingOffer offer, PairingKeys keys, byte[] recipientPublic, byte[] mlkemPublic, byte[] requestMessage, byte[] ephemeralPrivate)
    {
        var requestHash = SyncCrypto.Sha256(requestMessage);
        var plaintext = SyncCrypto.Frame(seed.ToArray(), SyncCrypto.U64((ulong)offer.ExpiresAt));
        try
        {
            if (mlkemPublic.Length == 0)
            {
                var info = SyncCrypto.Frame(
                    SyncCrypto.Label("pairing-seed"),
                    keys.Id,
                    Encoding(offer.ServerAddress),
                    recipientPublic,
                    offer.PublicKey,
                    requestHash);
                return SyncCrypto.HpkeSeal(SyncCrypto.HpkeModeAuth, recipientPublic, offer.PrivateKey, ephemeralPrivate, info, plaintext);
            }

            if (mlkemPublic.Length != PostQuantum.MlKemPublicSize || offer.Capability != PostQuantum.HybridCapability || !PostQuantum.MlKemWorks)
            {
                throw new CryptographicException("This device cannot seal a hybrid pairing.");
            }

            var hybridInfo = SyncCrypto.Frame(
                SyncCrypto.Label("pairing-pq"),
                keys.Id,
                Encoding(offer.ServerAddress),
                recipientPublic,
                offer.PublicKey,
                mlkemPublic,
                requestHash);
            var exported = SyncCrypto.HpkeAuthExport(recipientPublic, offer.PrivateKey, ephemeralPrivate, hybridInfo, SyncCrypto.Label("pairing-pq"));
            try
            {
                var encapsulated = PostQuantum.MlKemEncapsulate(mlkemPublic);
                try
                {
                    var material = HybridSeedMaterial(exported.Exporter, encapsulated.Shared);
                    try
                    {
                        var aad = SyncCrypto.Frame(
                            SyncCrypto.Label("pairing-hybrid-aad"),
                            keys.Id,
                            Encoding(offer.ServerAddress),
                            recipientPublic,
                            offer.PublicKey,
                            mlkemPublic,
                            encapsulated.Ciphertext,
                            exported.Encapsulated,
                            requestHash,
                            [offer.Capability]);
                        var seedCiphertext = SyncCrypto.GcmSeal(material.Key, material.Nonce, plaintext, aad);
                        return SyncCrypto.Concat(exported.Encapsulated, encapsulated.Ciphertext, seedCiphertext);
                    }
                    finally
                    {
                        CryptographicOperations.ZeroMemory(material.Key);
                        CryptographicOperations.ZeroMemory(material.Nonce);
                    }
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(encapsulated.Shared);
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(exported.Exporter);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plaintext);
        }
    }

    public static byte[] SealResponse(PairingOffer offer, PairingKeys keys, byte[] recipientPublic, byte[] requestMessage, byte[] hpkeSealed, byte[] nonce)
    {
        var requestHash = SyncCrypto.Sha256(requestMessage);
        var plain = SyncCrypto.Frame(offer.PublicKey, offer.Random, hpkeSealed);
        var aad = SyncCrypto.Frame(
            SyncCrypto.Label("pairing-response"),
            keys.Id,
            Encoding(offer.ServerAddress),
            recipientPublic,
            requestHash);
        return SyncCrypto.Concat([SyncCrypto.Version], nonce, SyncCrypto.GcmSeal(keys.ResponseKey, nonce, plain, aad));
    }

    public static AccountKeys OpenResponse(string code, string serverAddress, byte[] recipientPrivate, byte[] recipientPublic, byte[] requestMessage, byte[] response, long nowSeconds, ReadOnlySpan<byte> mlkemSeed)
    {
        var parsed = ReadCode(code);
        var keys = KeysFor(parsed.Commitment);
        var address = ServerAddress.Canonical(serverAddress);
        var requestHash = SyncCrypto.Sha256(requestMessage);
        var aad = SyncCrypto.Frame(
            SyncCrypto.Label("pairing-response"),
            keys.Id,
            Encoding(address),
            recipientPublic,
            requestHash);
        var plain = OpenVersioned(keys.ResponseKey, aad, response);
        if (!TrySplitResponse(plain, out var senderPublic, out var random, out var sealedSeed))
        {
            throw new CryptographicException("The pairing response has the wrong shape.");
        }

        var actual = CommitmentOf(senderPublic, random, parsed.Capability);
        if (!SyncCrypto.FixedTimeEquals(actual, parsed.Commitment))
        {
            throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
        }

        byte[]? opened = null;
        var seed = Array.Empty<byte>();
        try
        {
            opened = mlkemSeed.Length == 0
                ? OpenClassicalSeed(sealedSeed, keys, address, recipientPrivate, recipientPublic, senderPublic, requestHash)
                : OpenHybridSeed(sealedSeed, keys, address, recipientPrivate, recipientPublic, senderPublic, requestHash, mlkemSeed, parsed.Capability);
            if (!TrySplitSeed(opened, out seed, out var expiry))
            {
                throw new CryptographicException("The pairing seed has the wrong shape.");
            }

            if (nowSeconds >= expiry)
            {
                throw new CryptographicException("That pairing code has expired.");
            }

            return AccountKeys.FromSeed(seed);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(seed);
            if (opened is not null)
            {
                CryptographicOperations.ZeroMemory(opened);
            }
        }
    }

    private static byte[] OpenClassicalSeed(byte[] sealedSeed, PairingKeys keys, string address, byte[] recipientPrivate, byte[] recipientPublic, byte[] senderPublic, byte[] requestHash)
    {
        if (sealedSeed.Length != ClassicalSealedSize)
        {
            throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
        }

        var info = SyncCrypto.Frame(
            SyncCrypto.Label("pairing-seed"),
            keys.Id,
            Encoding(address),
            recipientPublic,
            senderPublic,
            requestHash);
        try
        {
            return SyncCrypto.HpkeOpen(
                SyncCrypto.HpkeModeAuth,
                recipientPrivate,
                recipientPublic,
                senderPublic,
                sealedSeed[..SyncCrypto.X25519Size],
                sealedSeed[SyncCrypto.X25519Size..],
                info);
        }
        catch (CryptographicException)
        {
            throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
        }
    }

    private static byte[] OpenHybridSeed(byte[] sealedSeed, PairingKeys keys, string address, byte[] recipientPrivate, byte[] recipientPublic, byte[] senderPublic, byte[] requestHash, ReadOnlySpan<byte> mlkemSeed, byte capability)
    {
        if (sealedSeed.Length != HybridSealedSize || !PostQuantum.MlKemWorks)
        {
            throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
        }

        var encapsulated = sealedSeed[..SyncCrypto.X25519Size];
        var mlkemCiphertext = sealedSeed[SyncCrypto.X25519Size..(SyncCrypto.X25519Size + PostQuantum.MlKemCiphertextSize)];
        var seedCiphertext = sealedSeed[(SyncCrypto.X25519Size + PostQuantum.MlKemCiphertextSize)..];
        var mlkemPublic = PostQuantum.MlKemPublic(mlkemSeed);
        var info = SyncCrypto.Frame(
            SyncCrypto.Label("pairing-pq"),
            keys.Id,
            Encoding(address),
            recipientPublic,
            senderPublic,
            mlkemPublic,
            requestHash);
        byte[]? exporter = null;
        byte[]? shared = null;
        try
        {
            try
            {
                exporter = SyncCrypto.HpkeAuthExporter(recipientPrivate, recipientPublic, senderPublic, encapsulated, info, SyncCrypto.Label("pairing-pq"));
                shared = PostQuantum.MlKemDecapsulate(mlkemSeed, mlkemCiphertext);
            }
            catch (CryptographicException)
            {
                throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
            }

            var material = HybridSeedMaterial(exporter, shared);
            try
            {
                var aad = SyncCrypto.Frame(
                    SyncCrypto.Label("pairing-hybrid-aad"),
                    keys.Id,
                    Encoding(address),
                    recipientPublic,
                    senderPublic,
                    mlkemPublic,
                    mlkemCiphertext,
                    encapsulated,
                    requestHash,
                    [capability]);
                try
                {
                    return SyncCrypto.GcmOpen(material.Key, material.Nonce, seedCiphertext, aad);
                }
                catch (CryptographicException)
                {
                    throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(material.Key);
                CryptographicOperations.ZeroMemory(material.Nonce);
            }
        }
        finally
        {
            if (exporter is not null)
            {
                CryptographicOperations.ZeroMemory(exporter);
            }

            if (shared is not null)
            {
                CryptographicOperations.ZeroMemory(shared);
            }
        }
    }

    private static (byte[] Key, byte[] Nonce) HybridSeedMaterial(ReadOnlySpan<byte> exporter, ReadOnlySpan<byte> mlkemShared)
    {
        byte[]? ikm = null;
        byte[]? prk = null;
        byte[]? okm = null;
        try
        {
            ikm = SyncCrypto.Concat(exporter.ToArray(), mlkemShared.ToArray());
            prk = SyncCrypto.Extract(SyncCrypto.Label("pairing-hybrid"), ikm);
            okm = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-seed-key")), SyncCrypto.RecordOkmSize);
            return (okm[..SyncCrypto.KeySize], okm[SyncCrypto.KeySize..]);
        }
        finally
        {
            if (ikm is not null)
            {
                CryptographicOperations.ZeroMemory(ikm);
            }

            if (prk is not null)
            {
                CryptographicOperations.ZeroMemory(prk);
            }

            if (okm is not null)
            {
                CryptographicOperations.ZeroMemory(okm);
            }
        }
    }

    private readonly record struct OpenedRequest(byte[] RecipientPublic, byte[] MlKemPublic);

    private static bool TryOpenRequest(PairingKeys keys, PairingOffer offer, byte[] message, out OpenedRequest opened, out bool authenticationFailed)
    {
        opened = default;
        authenticationFailed = false;
        if (message.Length == 0 || message[0] != SyncCrypto.Version)
        {
            return false;
        }

        if (message.Length == ClassicalRequestSize)
        {
            try
            {
                var recipient = OpenVersioned(keys.RequestKey, SyncCrypto.Frame(SyncCrypto.Label("pairing-request"), keys.Id, Encoding(offer.ServerAddress)), message);
                if (recipient.Length != SyncCrypto.X25519Size)
                {
                    return false;
                }

                opened = new OpenedRequest(recipient, []);
                return true;
            }
            catch (CryptographicException)
            {
                authenticationFailed = true;
                return false;
            }
        }

        if (message.Length != HybridRequestSize || offer.Capability != PostQuantum.HybridCapability || !PostQuantum.MlKemWorks)
        {
            return false;
        }

        try
        {
            var plain = OpenVersioned(keys.RequestKey, SyncCrypto.Frame(SyncCrypto.Label("pairing-request-pq"), keys.Id, Encoding(offer.ServerAddress)), message);
            var offset = 0;
            if (!TryTake(plain, ref offset, out var recipient) || recipient.Length != SyncCrypto.X25519Size)
            {
                return false;
            }

            if (!TryTake(plain, ref offset, out var mlkem) || mlkem.Length != PostQuantum.MlKemPublicSize || offset != plain.Length)
            {
                return false;
            }

            opened = new OpenedRequest(recipient, mlkem);
            return true;
        }
        catch (CryptographicException)
        {
            authenticationFailed = true;
            return false;
        }
    }

    private static void ValidateConfirmation(string confirmation)
    {
        var compact = confirmation.Replace("-", "", StringComparison.Ordinal).Replace(" ", "", StringComparison.Ordinal);
        if (compact.Length != ConfirmationCharacters)
        {
            throw new FormatException("That confirmation code has the wrong length.");
        }

        var rawBits = SyncCrypto.CharsToBits(compact[..ConfirmationDataCharacters]);
        if (rawBits.Length < ConfirmationBitsLength)
        {
            throw new FormatException("That confirmation code is too short.");
        }

        var bits = rawBits[..ConfirmationBitsLength];
        bits[ConfirmationBitsLength - 1] &= 0xf0;
        var check = SyncCrypto.Sha256(SyncCrypto.Frame(SyncCrypto.Label("confirm-check"), bits));
        var expected = SyncCrypto.BitsToChars(bits, ConfirmationDataCharacters) + SyncCrypto.BitsToChars(check, 1);
        var normalized = SyncCrypto.BitsToChars(SyncCrypto.CharsToBits(confirmation), ConfirmationCharacters);
        if (!string.Equals(expected, normalized, StringComparison.OrdinalIgnoreCase))
        {
            throw new FormatException("That confirmation code does not match its check character.");
        }
    }

    private static byte CapabilityOf(char raw)
    {
        var symbol = char.ToUpperInvariant(raw) switch
        {
            'O' => '0',
            'I' or 'L' => '1',
            var other => other,
        };
        if (symbol == '0')
        {
            return 0;
        }

        if (symbol == '1')
        {
            return PostQuantum.HybridCapability;
        }

        throw new FormatException("That pairing code has an unknown capability.");
    }

    private static bool TrySplitResponse(byte[] plain, out byte[] senderPublic, out byte[] random, out byte[] sealedSeed)
    {
        senderPublic = [];
        random = [];
        sealedSeed = [];
        var offset = 0;
        if (!TryTake(plain, ref offset, out senderPublic) || senderPublic.Length != SyncCrypto.X25519Size)
        {
            return false;
        }

        if (!TryTake(plain, ref offset, out random) || random.Length != SyncCrypto.IdSize)
        {
            return false;
        }

        if (!TryTake(plain, ref offset, out sealedSeed) || offset != plain.Length)
        {
            return false;
        }

        return sealedSeed.Length > SyncCrypto.X25519Size;
    }

    private static bool TrySplitSeed(byte[] plain, out byte[] seed, out long expiry)
    {
        seed = [];
        expiry = 0;
        var offset = 0;
        if (!TryTake(plain, ref offset, out seed) || seed.Length != SyncCrypto.SeedSize)
        {
            return false;
        }

        if (!TryTake(plain, ref offset, out var expiryBytes) || expiryBytes.Length != 8 || offset != plain.Length)
        {
            return false;
        }

        expiry = (long)System.Buffers.Binary.BinaryPrimitives.ReadUInt64BigEndian(expiryBytes);
        return true;
    }

    private static bool TryTake(byte[] plain, ref int offset, out byte[] field)
    {
        field = [];
        if (offset + 4 > plain.Length)
        {
            return false;
        }

        var length = (int)System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(plain.AsSpan(offset, 4));
        offset += 4;
        if (length < 0 || offset + length > plain.Length)
        {
            return false;
        }

        field = plain.AsSpan(offset, length).ToArray();
        offset += length;
        return true;
    }

    private static byte[] OpenVersioned(byte[] key, byte[] aad, byte[] message)
    {
        if (message.Length < 1 + SyncCrypto.GcmNonceSize + SyncCrypto.GcmTagSize || message[0] != SyncCrypto.Version)
        {
            throw new CryptographicException("The pairing message version is not recognised.");
        }

        var nonce = message.AsSpan(1, SyncCrypto.GcmNonceSize);
        return SyncCrypto.GcmOpen(key, nonce, message.AsSpan(1 + SyncCrypto.GcmNonceSize), aad);
    }

    private static byte[] Encoding(string address) => System.Text.Encoding.ASCII.GetBytes(address);
}
