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
    public required byte[] AckKey { get; init; }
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

/// <summary>A pairing 2 hello that an existing device opened: who is asking and the keys it offered.</summary>
public sealed class PairingHello
{
    public required byte[] Message { get; init; }
    public required byte[] RequestHash { get; init; }
    public required byte[] PublicKey { get; init; }
    public required byte[] MlKemPublicKey { get; init; }
    public required byte[] Thumbprint { get; init; }
    public required string Platform { get; init; }
    public required string Name { get; init; }
    public required byte[] WrapKey { get; init; }
}

public sealed class PairingAck
{
    public required byte[] Message { get; init; }
    public required string Digits { get; init; }
}

/// <summary>What the new device keeps while it waits for the answer to its pairing 2 hello.</summary>
public sealed class PairingGuest
{
    public required string CodeText { get; init; }
    public required PairingCode Code { get; init; }
    public required PairingKeys Keys { get; init; }
    public required string ServerAddress { get; init; }
    public required byte[] PrivateKey { get; init; }
    public required byte[] PublicKey { get; init; }
    public required byte[] MlKemSeed { get; init; }
    public required byte[] MlKemPublic { get; init; }
    public required byte[] Hello { get; init; }
    public byte[] RequestHash => SyncCrypto.Sha256(Hello);
}

public static class Pairing
{
    public const byte PairingTwoCapability = 2;

    /// <summary>The bit of a code that the new device shows for an existing device to scan; it always comes with the pairing 2 bit.</summary>
    public const byte ScannedCapability = 4;
    private const byte KnownCapabilities = PostQuantum.HybridCapability | PairingTwoCapability | ScannedCapability;
    private const int CapabilityValues = 8;
    public const int PlatformMaxBytes = 32;
    public const int DeviceNameMaxBytes = 64;
    private const int HelloFields = 6;
    private const int ScannedHelloFields = HelloFields + 1;
    private const int AckFields = 3;
    private const int CheckBytes = 4;
    private const uint CheckModulus = 1_000_000;
    private const int CheckDigits = 6;
    private const int EpochFieldSize = 8;

    private const int PairingCodeCharacters = 25;
    private const int CommitmentCharacters = 20;
    private const int ConfirmationCharacters = 13;
    private const int ConfirmationDataCharacters = 12;
    private const int ConfirmationBitsLength = 8;
    private const int ClassicalRequestSize = 1 + SyncCrypto.GcmNonceSize + SyncCrypto.X25519Size + SyncCrypto.GcmTagSize;
    private const int HybridRequestPlainSize = 4 + SyncCrypto.X25519Size + 4 + PostQuantum.MlKemPublicSize;
    private const int HybridRequestSize = 1 + SyncCrypto.GcmNonceSize + HybridRequestPlainSize + SyncCrypto.GcmTagSize;
    private const int SeedPlaintextOverhead = 4 + 4 + EpochFieldSize;
    private const int ClassicalSealedOverhead = SyncCrypto.X25519Size + SeedPlaintextOverhead + SyncCrypto.GcmTagSize;
    private const int HybridSealedOverhead = SyncCrypto.X25519Size + PostQuantum.MlKemCiphertextSize + SeedPlaintextOverhead + SyncCrypto.GcmTagSize;

    public static bool IsHybrid(byte capability) => (capability & PostQuantum.HybridCapability) != 0;

    public static bool IsPairingTwo(byte capability) => (capability & PairingTwoCapability) != 0;

    public static bool IsScannedCode(byte capability) => (capability & ScannedCapability) != 0;

    private static bool IsKnownCapability(byte capability) =>
        (capability & ~KnownCapabilities) == 0 && (!IsScannedCode(capability) || IsPairingTwo(capability));

    public static PairingOffer CreateOffer(string serverAddress, long nowSeconds, bool pairingTwo)
    {
        var address = ServerAddress.Canonical(serverAddress);
        var secret = SyncCrypto.Random(SyncCrypto.X25519Size);
        var random = SyncCrypto.Random(SyncCrypto.IdSize);
        var publicKey = SyncCrypto.X25519Public(secret);
        var hybrid = PostQuantum.MlKemWorks ? PostQuantum.HybridCapability : (byte)0;
        var capability = (byte)(hybrid | (pairingTwo ? PairingTwoCapability : 0));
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

    /// <summary>
    /// The offer of this device for a code that a new device shows. The code commits to the new device's key, so this
    /// device's key pair and random bytes are fresh and not part of the code.
    /// </summary>
    public static PairingOffer CreateScannedOffer(string code, string serverAddress, long nowSeconds)
    {
        var parsed = ReadCode(code);
        if (!IsScannedCode(parsed.Capability))
        {
            throw new FormatException("That pairing code is not one a new device shows.");
        }

        var secret = SyncCrypto.Random(SyncCrypto.X25519Size);
        return new PairingOffer
        {
            PrivateKey = secret,
            PublicKey = SyncCrypto.X25519Public(secret),
            Random = SyncCrypto.Random(SyncCrypto.IdSize),
            Commitment = parsed.Commitment,
            Code = CodeFor(parsed.Commitment, parsed.Capability),
            Capability = parsed.Capability,
            ExpiresAt = nowSeconds + SyncCrypto.PairingWindowSeconds,
            ServerAddress = ServerAddress.Canonical(serverAddress),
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
        if (!IsKnownCapability(capability))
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
            AckKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-ack-envelope-key")), SyncCrypto.KeySize),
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

    /// <summary>The new device's hello of pairing 2: its keys, the thumbprint of its sign-in key, its platform, its name and its wrap key.</summary>
    public static PairingGuest StartGuest(string code, string serverAddress, byte[] thumbprint, string platform, string name, byte[] wrapKey)
    {
        var parsed = ReadCode(code);
        if (!IsPairingTwo(parsed.Capability))
        {
            throw new FormatException("That pairing code needs the older pairing steps.");
        }

        if (IsScannedCode(parsed.Capability))
        {
            throw new FormatException("Scan this code with Yank on a device that is already set up.");
        }

        var platformBytes = System.Text.Encoding.UTF8.GetBytes(platform);
        var nameBytes = System.Text.Encoding.UTF8.GetBytes(name);
        if (thumbprint.Length != SyncCrypto.KeySize || wrapKey.Length != SyncCrypto.X25519Size
            || platformBytes.Length is < 1 or > PlatformMaxBytes || nameBytes.Length is < 1 or > DeviceNameMaxBytes)
        {
            throw new ArgumentException("The pairing hello fields have the wrong size.");
        }

        var address = ServerAddress.Canonical(serverAddress);
        var keys = KeysFor(parsed.Commitment);
        var privateKey = SyncCrypto.Random(SyncCrypto.X25519Size);
        var publicKey = SyncCrypto.X25519Public(privateKey);
        var mlkemSeed = IsHybrid(parsed.Capability) && PostQuantum.MlKemWorks ? PostQuantum.GenerateMlKemSeed() : [];
        var mlkemPublic = mlkemSeed.Length == 0 ? [] : PostQuantum.MlKemPublic(mlkemSeed);
        var plaintext = SyncCrypto.Frame(publicKey, mlkemPublic, thumbprint, platformBytes, nameBytes, wrapKey);
        var aad = SyncCrypto.Frame(SyncCrypto.Label("pairing-hello"), keys.Id, Encoding(address));
        var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
        return new PairingGuest
        {
            CodeText = code,
            Code = parsed,
            Keys = keys,
            ServerAddress = address,
            PrivateKey = privateKey,
            PublicKey = publicKey,
            MlKemSeed = mlkemSeed,
            MlKemPublic = mlkemPublic,
            Hello = SyncCrypto.Concat([SyncCrypto.Version], nonce, SyncCrypto.GcmSeal(keys.RequestKey, nonce, plaintext, aad)),
        };
    }

    /// <summary>
    /// Opens a hello that the offer's code authenticates. A message in the mailbox that does not open under the
    /// code, or has the wrong shape, is not a hello for this offer and gives null.
    /// </summary>
    public static PairingHello? OpenHello(PairingOffer offer, byte[] message)
    {
        var keys = KeysFor(offer.Commitment);
        try
        {
            var plain = OpenVersioned(keys.RequestKey, SyncCrypto.Frame(SyncCrypto.Label("pairing-hello"), keys.Id, Encoding(offer.ServerAddress)), message);
            var scanned = IsScannedCode(offer.Capability);
            var fieldCount = scanned ? ScannedHelloFields : HelloFields;
            var fields = new byte[fieldCount][];
            var offset = 0;
            for (var index = 0; index < fieldCount; index++)
            {
                if (!TryTake(plain, ref offset, out fields[index]))
                {
                    return null;
                }
            }

            if (scanned && (fields[6].Length != SyncCrypto.IdSize
                || !SyncCrypto.FixedTimeEquals(CommitmentOf(fields[0], fields[6], offer.Capability), offer.Commitment)))
            {
                return null;
            }

            var mlkem = fields[1];
            var mlkemAllowed = mlkem.Length == PostQuantum.MlKemPublicSize && IsHybrid(offer.Capability) && PostQuantum.MlKemWorks && PostQuantum.MlKemPublicParses(mlkem);
            if (offset != plain.Length
                || fields[0].Length != SyncCrypto.X25519Size
                || fields[2].Length != SyncCrypto.KeySize
                || fields[5].Length != SyncCrypto.X25519Size
                || (mlkem.Length != 0 && !mlkemAllowed)
                || fields[3].Length is < 1 or > PlatformMaxBytes
                || fields[4].Length is < 1 or > DeviceNameMaxBytes)
            {
                return null;
            }

            var strict = new System.Text.UTF8Encoding(false, true);
            return new PairingHello
            {
                Message = message,
                RequestHash = SyncCrypto.Sha256(message),
                PublicKey = fields[0],
                MlKemPublicKey = mlkem,
                Thumbprint = fields[2],
                Platform = strict.GetString(fields[3]),
                Name = strict.GetString(fields[4]),
                WrapKey = fields[5],
            };
        }
        catch (Exception ex) when (ex is CryptographicException or ArgumentException)
        {
            return null;
        }
    }

    /// <summary>The host's answer to the hello the person picked, with the six digits it shows beside it.</summary>
    public static PairingAck SealAck(PairingOffer offer, PairingHello hello)
    {
        var keys = KeysFor(offer.Commitment);
        var shared = SyncCrypto.X25519Agree(offer.PrivateKey, hello.PublicKey);
        var transcript = Transcript(keys.Id, offer.ServerAddress, offer.PublicKey, hello.PublicKey, hello.MlKemPublicKey, hello.RequestHash, offer.Capability);
        var proof = ProofOf(shared, transcript);
        var aad = SyncCrypto.Frame(SyncCrypto.Label("pairing-ack"), keys.Id, Encoding(offer.ServerAddress), hello.RequestHash);
        var nonce = SyncCrypto.Random(SyncCrypto.GcmNonceSize);
        var plain = SyncCrypto.Frame(offer.PublicKey, offer.Random, proof.Mac);
        return new PairingAck
        {
            Message = SyncCrypto.Concat([SyncCrypto.Version], nonce, SyncCrypto.GcmSeal(keys.AckKey, nonce, plain, aad)),
            Digits = proof.Digits,
        };
    }

    /// <summary>
    /// The digits for the new device once the mailbox holds the host's answer, or null while none is there. An
    /// answer from a key the code does not name, or with a wrong proof, throws.
    /// </summary>
    public static string? OpenAck(PairingGuest guest, IReadOnlyList<byte[]> responses)
    {
        var aad = SyncCrypto.Frame(SyncCrypto.Label("pairing-ack"), guest.Keys.Id, Encoding(guest.ServerAddress), guest.RequestHash);
        foreach (var message in responses)
        {
            byte[] plain;
            try
            {
                plain = OpenVersioned(guest.Keys.AckKey, aad, message);
            }
            catch (CryptographicException)
            {
                continue;
            }

            var fields = new byte[AckFields][];
            var offset = 0;
            for (var index = 0; index < AckFields; index++)
            {
                if (!TryTake(plain, ref offset, out fields[index]))
                {
                    throw new CryptographicException("The pairing answer has the wrong shape.");
                }
            }

            if (offset != plain.Length || fields[0].Length != SyncCrypto.X25519Size || fields[1].Length != SyncCrypto.IdSize || fields[2].Length != SyncCrypto.KeySize)
            {
                throw new CryptographicException("The pairing answer has the wrong shape.");
            }

            if (!SyncCrypto.FixedTimeEquals(CommitmentOf(fields[0], fields[1], guest.Code.Capability), guest.Code.Commitment))
            {
                throw new CryptographicException("The pairing answer was not sent by the device that showed the code.");
            }

            var transcript = Transcript(guest.Keys.Id, guest.ServerAddress, fields[0], guest.PublicKey, guest.MlKemPublic, guest.RequestHash, guest.Code.Capability);
            var proof = ProofOf(SyncCrypto.X25519Agree(guest.PrivateKey, fields[0]), transcript);
            if (!SyncCrypto.FixedTimeEquals(proof.Mac, fields[2]))
            {
                throw new CryptographicException("The other device did not prove that it holds the code.");
            }

            return proof.Digits;
        }

        return null;
    }

    /// <summary>The key chain the host sent in answer to the hello, opened only after the answer's proof was checked.</summary>
    public static AccountKeys OpenGuestResponse(PairingGuest guest, byte[] response, long nowSeconds) =>
        OpenResponse(guest.CodeText, guest.ServerAddress, guest.PrivateKey, guest.PublicKey, guest.Hello, response, nowSeconds, guest.MlKemSeed);

    private static byte[] Transcript(byte[] pairingId, string serverAddress, byte[] hostPublic, byte[] guestPublic, byte[] mlkemPublic, byte[] requestHash, byte capability) =>
        SyncCrypto.Frame(SyncCrypto.Label("pairing-transcript"), pairingId, Encoding(serverAddress), hostPublic, guestPublic, mlkemPublic, requestHash, [capability]);

    private static (byte[] Mac, string Digits) ProofOf(byte[] shared, byte[] transcript)
    {
        var prk = SyncCrypto.Extract(SyncCrypto.Label("pairing-ack"), shared);
        var macKey = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-ack-key"), transcript), SyncCrypto.KeySize);
        var mac = SyncCrypto.Extract(macKey, SyncCrypto.Frame(SyncCrypto.Label("pairing-ack-mac"), transcript));
        var checkBytes = SyncCrypto.Expand(prk, SyncCrypto.Frame(SyncCrypto.Label("pairing-check-digits"), transcript), CheckBytes);
        var number = System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(checkBytes) % CheckModulus;
        return (mac, number.ToString(System.Globalization.CultureInfo.InvariantCulture).PadLeft(CheckDigits, '0'));
    }

    public static byte[] SealSeed(ReadOnlySpan<byte> chain, PairingOffer offer, PairingKeys keys, byte[] recipientPublic, byte[] mlkemPublic, byte[] requestMessage, byte[] ephemeralPrivate)
    {
        if (!AccountKeys.IsChainSize(chain.Length))
        {
            throw new ArgumentException("A key chain is 20 to 320 bytes in steps of 20.", nameof(chain));
        }

        var requestHash = SyncCrypto.Sha256(requestMessage);
        var plaintext = SyncCrypto.Frame(chain.ToArray(), SyncCrypto.U64((ulong)offer.ExpiresAt));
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
                return SyncCrypto.HpkeSeal(SyncCrypto.HpkeModeAuth, recipientPublic, offer.PrivateKey, ephemeralPrivate, info, plaintext, ReadOnlySpan<byte>.Empty);
            }

            if (mlkemPublic.Length != PostQuantum.MlKemPublicSize || !IsHybrid(offer.Capability) || !PostQuantum.MlKemWorks)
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

            return AccountKeys.FromChain(seed);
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
        if (!AccountKeys.IsChainSize(sealedSeed.Length - ClassicalSealedOverhead))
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
                info,
                ReadOnlySpan<byte>.Empty);
        }
        catch (CryptographicException)
        {
            throw new CryptographicException("The pairing response was not sealed by the device that showed the code.");
        }
    }

    private static byte[] OpenHybridSeed(byte[] sealedSeed, PairingKeys keys, string address, byte[] recipientPrivate, byte[] recipientPublic, byte[] senderPublic, byte[] requestHash, ReadOnlySpan<byte> mlkemSeed, byte capability)
    {
        if (!AccountKeys.IsChainSize(sealedSeed.Length - HybridSealedOverhead) || !PostQuantum.MlKemWorks)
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

        if (message.Length != HybridRequestSize || !IsHybrid(offer.Capability) || !PostQuantum.MlKemWorks)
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
        for (byte capability = 0; capability < CapabilityValues; capability++)
        {
            if (SyncCrypto.CodeCharacter(capability) == symbol && IsKnownCapability(capability))
            {
                return capability;
            }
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
        if (!TryTake(plain, ref offset, out seed) || !AccountKeys.IsChainSize(seed.Length))
        {
            return false;
        }

        if (!TryTake(plain, ref offset, out var expiryBytes) || expiryBytes.Length != EpochFieldSize || offset != plain.Length)
        {
            return false;
        }

        expiry = (long)System.Buffers.Binary.BinaryPrimitives.ReadUInt64BigEndian(expiryBytes);
        return true;
    }

    internal static bool TryTake(byte[] plain, ref int offset, out byte[] field)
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
