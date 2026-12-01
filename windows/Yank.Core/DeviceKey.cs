// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

public interface IDeviceKey
{
    byte[] X { get; }
    byte[] Y { get; }
    byte[] Sign(byte[] message);
}

public sealed class LoadedDeviceKey
{
    public LoadedDeviceKey(IDeviceKey key, bool replaced)
    {
        Key = key;
        Replaced = replaced;
    }

    public IDeviceKey Key { get; }
    public bool Replaced { get; }
}

public interface IDeviceKeyStore
{
    LoadedDeviceKey LoadOrCreate(string serverAddress);
    void Delete(string serverAddress);
}

public sealed class SoftwareDeviceKey : IDeviceKey, IDisposable
{
    private readonly ECDsa _ecdsa;
    private readonly object _gate = new();

    private SoftwareDeviceKey(ECDsa ecdsa, byte[] x, byte[] y)
    {
        _ecdsa = ecdsa;
        X = x;
        Y = y;
    }

    public byte[] X { get; }
    public byte[] Y { get; }

    public static SoftwareDeviceKey Create()
    {
        var ecdsa = ECDsa.Create(ECCurve.NamedCurves.nistP256) ?? throw new CryptographicException("P-256 is not available.");
        try
        {
            var point = ecdsa.ExportParameters(false).Q;
            return new SoftwareDeviceKey(ecdsa, DeviceKeyCoordinates.Fixed32(point.X), DeviceKeyCoordinates.Fixed32(point.Y));
        }
        catch
        {
            ecdsa.Dispose();
            throw;
        }
    }

    public byte[] Sign(byte[] message)
    {
        lock (_gate)
        {
            var signature = _ecdsa.SignData(message, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
            if (signature.Length != 64)
            {
                throw new CryptographicException("The device key signature was not 64 bytes.");
            }

            return signature;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            _ecdsa.Dispose();
        }
    }
}

public sealed class MemoryDeviceKeyStore : IDeviceKeyStore
{
    private readonly Dictionary<string, SoftwareDeviceKey> _keys = new(StringComparer.Ordinal);
    private readonly object _gate = new();

    public LoadedDeviceKey LoadOrCreate(string serverAddress)
    {
        var canonical = ServerAddress.Canonical(serverAddress);
        lock (_gate)
        {
            if (_keys.TryGetValue(canonical, out var existing))
            {
                return new LoadedDeviceKey(existing, false);
            }

            var created = SoftwareDeviceKey.Create();
            _keys[canonical] = created;
            return new LoadedDeviceKey(created, false);
        }
    }

    public void Delete(string serverAddress)
    {
        var canonical = ServerAddress.Canonical(serverAddress);
        lock (_gate)
        {
            if (_keys.Remove(canonical, out var removed))
            {
                removed.Dispose();
            }
        }
    }
}

public static class DeviceKeyCoordinates
{
    public static byte[] Fixed32(byte[]? coordinate)
    {
        if (coordinate is null || coordinate.Length == 0 || coordinate.Length > 33)
        {
            throw new CryptographicException("The device key coordinate has the wrong length.");
        }

        if (coordinate.Length == 33)
        {
            if (coordinate[0] != 0)
            {
                throw new CryptographicException("The device key coordinate has the wrong length.");
            }

            coordinate = coordinate[1..];
        }

        if (coordinate.Length == 32)
        {
            return coordinate.ToArray();
        }

        var padded = new byte[32];
        coordinate.CopyTo(padded.AsSpan(32 - coordinate.Length));
        return padded;
    }
}
