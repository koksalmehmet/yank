// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Org.BouncyCastle.Crypto.Digests;
using Org.BouncyCastle.Crypto.Kems;
using Org.BouncyCastle.Crypto.Parameters;

namespace Yank.Core;

public static class PostQuantum
{
    public const int MlKemPublicSize = 1184;
    public const int MlKemCiphertextSize = 1088;
    public const int MlKemSeedSize = 64;
    public const int XWingPublicSize = 1216;
    public const int XWingEncapsulatedSize = 1120;
    public const int XWingSeedSize = 32;
    public const byte HybridCapability = 1;

    public static readonly byte[] XWingSuiteId = [0x48, 0x50, 0x4b, 0x45, 0x64, 0x7a, 0x00, 0x01, 0x00, 0x02];

    // draft-connolly-cfrg-xwing-kem-11 combiner label, the six ASCII bytes \./ and /^\
    private static readonly byte[] CombinerLabel = [0x5c, 0x2e, 0x2f, 0x2f, 0x5e, 0x5c];

    private static readonly bool MlKemReady = ProbeMlKem();
    private static readonly bool XWingReady = ProbeXWing();

    public static bool MlKemWorks => MlKemReady;
    public static bool XWingWorks => XWingReady;

    public static byte[] GenerateMlKemSeed()
    {
        if (!MlKemWorks)
        {
            throw new CryptographicException("ML-KEM-768 is not available.");
        }

        return SyncCrypto.Random(MlKemSeedSize);
    }

    public static byte[] MlKemPublic(ReadOnlySpan<byte> seed)
    {
        if (!MlKemWorks)
        {
            throw new CryptographicException("ML-KEM-768 is not available.");
        }

        return MlKemPublicUnchecked(seed);
    }

    public static bool MlKemPublicParses(ReadOnlySpan<byte> encoding)
    {
        if (!MlKemWorks || encoding.Length != MlKemPublicSize)
        {
            return false;
        }

        try
        {
            _ = MLKemPublicKeyParameters.FromEncoding(MLKemParameters.ml_kem_768, encoding.ToArray());
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }

    public static (byte[] Shared, byte[] Ciphertext) MlKemEncapsulate(ReadOnlySpan<byte> publicKey)
    {
        if (!MlKemWorks)
        {
            throw new CryptographicException("ML-KEM-768 is not available.");
        }

        var key = ParseMlKemPublic(publicKey);
        var encapsulator = new MLKemEncapsulator(MLKemParameters.ml_kem_768);
        encapsulator.Init(key);
        var ciphertext = new byte[encapsulator.EncapsulationLength];
        var shared = new byte[encapsulator.SecretLength];
        encapsulator.Encapsulate(ciphertext, 0, ciphertext.Length, shared, 0, shared.Length);
        if (ciphertext.Length != MlKemCiphertextSize || shared.Length != SyncCrypto.KeySize)
        {
            throw new CryptographicException("ML-KEM-768 encapsulation has the wrong length.");
        }

        return (shared, ciphertext);
    }

    public static byte[] MlKemDecapsulate(ReadOnlySpan<byte> seed, ReadOnlySpan<byte> ciphertext)
    {
        if (!MlKemWorks)
        {
            throw new CryptographicException("ML-KEM-768 is not available.");
        }

        if (ciphertext.Length != MlKemCiphertextSize)
        {
            throw new CryptographicException("ML-KEM-768 ciphertext has the wrong length.");
        }

        try
        {
            var decapsulator = new MLKemDecapsulator(MLKemParameters.ml_kem_768);
            decapsulator.Init(MlKemPrivate(seed));
            var shared = new byte[decapsulator.SecretLength];
            decapsulator.Decapsulate(ciphertext.ToArray(), 0, ciphertext.Length, shared, 0, shared.Length);
            if (shared.Length != SyncCrypto.KeySize)
            {
                throw new CryptographicException("ML-KEM-768 shared secret has the wrong length.");
            }

            return shared;
        }
        catch (CryptographicException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new CryptographicException("ML-KEM-768 decapsulation failed.", ex);
        }
    }

    public static byte[] XWingPublic(ReadOnlySpan<byte> seed)
    {
        if (!XWingWorks)
        {
            throw new CryptographicException("X-Wing is not available.");
        }

        return XWingPublicUnchecked(seed);
    }

    public static byte[] OpenXWing(ReadOnlySpan<byte> seed, ReadOnlySpan<byte> info, ReadOnlySpan<byte> encapsulated, ReadOnlySpan<byte> ciphertext)
    {
        if (!XWingWorks)
        {
            throw new InboxNeedsAnotherDeviceException();
        }

        if (encapsulated.Length != XWingEncapsulatedSize || ciphertext.Length == 0)
        {
            throw new CryptographicException("X-Wing ciphertext has the wrong length.");
        }

        var shared = XWingDecapsulate(seed, encapsulated);
        try
        {
            var schedule = SyncCrypto.Schedule(XWingSuiteId, SyncCrypto.HpkeModeBase, shared, info);
            try
            {
                return SyncCrypto.GcmOpen(schedule.Key, schedule.BaseNonce, ciphertext, ReadOnlySpan<byte>.Empty);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(schedule.Key);
                CryptographicOperations.ZeroMemory(schedule.BaseNonce);
                CryptographicOperations.ZeroMemory(schedule.ExporterSecret);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(shared);
        }
    }

    private static byte[] XWingPublicUnchecked(ReadOnlySpan<byte> seed)
    {
        var (mlkemSeed, scalar) = ExpandSeed(seed);
        try
        {
            return SyncCrypto.Concat(MlKemPublicUnchecked(mlkemSeed), SyncCrypto.X25519Public(scalar));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(mlkemSeed);
            CryptographicOperations.ZeroMemory(scalar);
        }
    }

    private static byte[] XWingDecapsulate(ReadOnlySpan<byte> seed, ReadOnlySpan<byte> encapsulated)
    {
        if (encapsulated.Length != XWingEncapsulatedSize)
        {
            throw new CryptographicException("X-Wing encapsulated key has the wrong length.");
        }

        var (mlkemSeed, scalar) = ExpandSeed(seed);
        try
        {
            var mlkemShared = DecapsulateUnchecked(mlkemSeed, encapsulated[..MlKemCiphertextSize]);
            try
            {
                var xCiphertext = encapsulated[MlKemCiphertextSize..].ToArray();
                var xShared = SyncCrypto.X25519Agree(scalar, xCiphertext);
                try
                {
                    var xPublic = SyncCrypto.X25519Public(scalar);
                    return Combine(mlkemShared, xShared, xCiphertext, xPublic);
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(xShared);
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(mlkemShared);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(mlkemSeed);
            CryptographicOperations.ZeroMemory(scalar);
        }
    }

    private static (byte[] Shared, byte[] Encapsulated) XWingEncapsulate(ReadOnlySpan<byte> publicKey)
    {
        if (publicKey.Length != XWingPublicSize)
        {
            throw new CryptographicException("X-Wing public key has the wrong length.");
        }

        var mlkemPublic = ParseMlKemPublic(publicKey[..MlKemPublicSize]);
        var xPublic = publicKey[MlKemPublicSize..].ToArray();
        byte[]? mlkemShared = null;
        var ephemeral = SyncCrypto.Random(SyncCrypto.X25519Size);
        try
        {
            byte[] mlkemCiphertext;
            (mlkemShared, mlkemCiphertext) = EncapsulateUnchecked(mlkemPublic);
            var xCiphertext = SyncCrypto.X25519Public(ephemeral);
            var xShared = SyncCrypto.X25519Agree(ephemeral, xPublic);
            try
            {
                var shared = Combine(mlkemShared, xShared, xCiphertext, xPublic);
                return (shared, SyncCrypto.Concat(mlkemCiphertext, xCiphertext));
            }
            finally
            {
                CryptographicOperations.ZeroMemory(xShared);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(ephemeral);
            if (mlkemShared is not null)
            {
                CryptographicOperations.ZeroMemory(mlkemShared);
            }
        }
    }

    private static byte[] Combine(ReadOnlySpan<byte> mlkemShared, ReadOnlySpan<byte> xShared, ReadOnlySpan<byte> xCiphertext, ReadOnlySpan<byte> xPublic)
    {
        var digest = new Sha3Digest(256);
        Block(digest, mlkemShared);
        Block(digest, xShared);
        Block(digest, xCiphertext);
        Block(digest, xPublic);
        Block(digest, CombinerLabel);
        var output = new byte[SyncCrypto.KeySize];
        digest.DoFinal(output, 0);
        return output;
    }

    private static (byte[] MlKemSeed, byte[] Scalar) ExpandSeed(ReadOnlySpan<byte> seed)
    {
        if (seed.Length != XWingSeedSize)
        {
            throw new CryptographicException("X-Wing seed must be 32 bytes.");
        }

        var shake = new ShakeDigest(256);
        shake.BlockUpdate(seed.ToArray(), 0, seed.Length);
        var expanded = new byte[MlKemSeedSize + SyncCrypto.X25519Size];
        shake.OutputFinal(expanded, 0, expanded.Length);
        var mlkemSeed = expanded[..MlKemSeedSize];
        var scalar = expanded[MlKemSeedSize..];
        CryptographicOperations.ZeroMemory(expanded);
        return (mlkemSeed, scalar);
    }

    private static MLKemPrivateKeyParameters MlKemPrivate(ReadOnlySpan<byte> seed)
    {
        if (seed.Length != MlKemSeedSize)
        {
            throw new CryptographicException("ML-KEM-768 seed must be 64 bytes.");
        }

        try
        {
            return MLKemPrivateKeyParameters.FromSeed(MLKemParameters.ml_kem_768, seed.ToArray());
        }
        catch (CryptographicException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new CryptographicException("ML-KEM-768 seed was rejected.", ex);
        }
    }

    private static byte[] MlKemPublicUnchecked(ReadOnlySpan<byte> seed)
    {
        var encoded = MlKemPrivate(seed).GetPublicKeyEncoded();
        if (encoded.Length != MlKemPublicSize)
        {
            throw new CryptographicException("ML-KEM-768 public key has the wrong length.");
        }

        return encoded;
    }

    private static byte[] DecapsulateUnchecked(ReadOnlySpan<byte> seed, ReadOnlySpan<byte> ciphertext)
    {
        var decapsulator = new MLKemDecapsulator(MLKemParameters.ml_kem_768);
        decapsulator.Init(MlKemPrivate(seed));
        var shared = new byte[decapsulator.SecretLength];
        decapsulator.Decapsulate(ciphertext.ToArray(), 0, ciphertext.Length, shared, 0, shared.Length);
        return shared;
    }

    private static (byte[] Shared, byte[] Ciphertext) EncapsulateUnchecked(MLKemPublicKeyParameters publicKey)
    {
        var encapsulator = new MLKemEncapsulator(MLKemParameters.ml_kem_768);
        encapsulator.Init(publicKey);
        var ciphertext = new byte[encapsulator.EncapsulationLength];
        var shared = new byte[encapsulator.SecretLength];
        encapsulator.Encapsulate(ciphertext, 0, ciphertext.Length, shared, 0, shared.Length);
        return (shared, ciphertext);
    }

    private static MLKemPublicKeyParameters ParseMlKemPublic(ReadOnlySpan<byte> encoding)
    {
        if (encoding.Length != MlKemPublicSize)
        {
            throw new CryptographicException("ML-KEM-768 public key has the wrong length.");
        }

        try
        {
            return MLKemPublicKeyParameters.FromEncoding(MLKemParameters.ml_kem_768, encoding.ToArray());
        }
        catch (CryptographicException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new CryptographicException("ML-KEM-768 public key is not valid.", ex);
        }
    }

    private static void Block(Sha3Digest digest, ReadOnlySpan<byte> data) => digest.BlockUpdate(data.ToArray(), 0, data.Length);

    private static bool ProbeMlKem()
    {
        byte[]? seed = null;
        byte[]? shared = null;
        byte[]? opened = null;
        try
        {
            seed = SyncCrypto.Random(MlKemSeedSize);
            var publicKey = MlKemPublicUnchecked(seed);
            var encapsulated = EncapsulateUnchecked(ParseMlKemPublic(publicKey));
            shared = encapsulated.Shared;
            opened = DecapsulateUnchecked(seed, encapsulated.Ciphertext);
            return publicKey.Length == MlKemPublicSize
                && encapsulated.Ciphertext.Length == MlKemCiphertextSize
                && shared.Length == SyncCrypto.KeySize
                && SyncCrypto.FixedTimeEquals(shared, opened);
        }
        catch (Exception)
        {
            return false;
        }
        finally
        {
            if (seed is not null)
            {
                CryptographicOperations.ZeroMemory(seed);
            }

            if (shared is not null)
            {
                CryptographicOperations.ZeroMemory(shared);
            }

            if (opened is not null)
            {
                CryptographicOperations.ZeroMemory(opened);
            }
        }
    }

    private static bool ProbeXWing()
    {
        byte[]? seed = null;
        byte[]? shared = null;
        byte[]? opened = null;
        try
        {
            seed = SyncCrypto.Random(XWingSeedSize);
            var publicKey = XWingPublicUnchecked(seed);
            var encapsulated = XWingEncapsulate(publicKey);
            shared = encapsulated.Shared;
            opened = XWingDecapsulate(seed, encapsulated.Encapsulated);
            if (publicKey.Length != XWingPublicSize
                || encapsulated.Encapsulated.Length != XWingEncapsulatedSize
                || !SyncCrypto.FixedTimeEquals(shared, opened))
            {
                return false;
            }

            var info = "yank-sync/1/probe"u8.ToArray();
            var message = "probe"u8.ToArray();
            var schedule = SyncCrypto.Schedule(XWingSuiteId, SyncCrypto.HpkeModeBase, opened, info);
            try
            {
                var sealedBytes = SyncCrypto.GcmSeal(schedule.Key, schedule.BaseNonce, message, ReadOnlySpan<byte>.Empty);
                var plain = SyncCrypto.GcmOpen(schedule.Key, schedule.BaseNonce, sealedBytes, ReadOnlySpan<byte>.Empty);
                return plain.AsSpan().SequenceEqual(message);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(schedule.Key);
                CryptographicOperations.ZeroMemory(schedule.BaseNonce);
                CryptographicOperations.ZeroMemory(schedule.ExporterSecret);
            }
        }
        catch (Exception)
        {
            return false;
        }
        finally
        {
            if (seed is not null)
            {
                CryptographicOperations.ZeroMemory(seed);
            }

            if (shared is not null)
            {
                CryptographicOperations.ZeroMemory(shared);
            }

            if (opened is not null)
            {
                CryptographicOperations.ZeroMemory(opened);
            }
        }
    }
}
