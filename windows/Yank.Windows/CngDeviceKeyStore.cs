// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security.Cryptography;
using System.Text;

namespace Yank.Windows;

internal sealed class CngDeviceKeyStore : IDeviceKeyStore, IDisposable
{
    private const int NteExists = unchecked((int)0x8009000F);
    private const int NteNoMemory = unchecked((int)0x8009000E);
    private const int NteBadProvider = unchecked((int)0x80090013);
    private const int NteBadProvType = unchecked((int)0x80090014);
    private const int NteProvTypeNotDef = unchecked((int)0x80090017);
    private const int NteProviderDllFail = unchecked((int)0x8009001D);
    private const int NteProvDllNotFound = unchecked((int)0x8009001E);
    private const int NteSysError = unchecked((int)0x80090021);
    private const int NteNotSupported = unchecked((int)0x80090029);
    private const int NteDeviceNotReady = unchecked((int)0x80090030);
    private const int NteDeviceNotFound = unchecked((int)0x80090035);

    private readonly Dictionary<string, CngDeviceKey> _open = new(StringComparer.Ordinal);
    private readonly object _gate = new();

    public LoadedDeviceKey LoadOrCreate(string serverAddress)
    {
        var name = KeyName(ServerAddress.Canonical(serverAddress));
        lock (_gate)
        {
            if (_open.TryGetValue(name, out var cached))
            {
                return new LoadedDeviceKey(cached, false);
            }

            var platform = Probe(name, CngProvider.MicrosoftPlatformCryptoProvider);
            if (platform == KeyPresence.Present)
            {
                return OpenOrReplace(name, CngProvider.MicrosoftPlatformCryptoProvider);
            }

            var software = Probe(name, CngProvider.MicrosoftSoftwareKeyStorageProvider);
            if (software == KeyPresence.Present)
            {
                return OpenOrReplace(name, CngProvider.MicrosoftSoftwareKeyStorageProvider);
            }

            var created = CreateFresh(name, platform);
            _open[name] = created;
            return new LoadedDeviceKey(created, false);
        }
    }

    public void Delete(string serverAddress)
    {
        var name = KeyName(ServerAddress.Canonical(serverAddress));
        lock (_gate)
        {
            if (_open.Remove(name, out var open))
            {
                open.Dispose();
            }

            TryDelete(name, CngProvider.MicrosoftPlatformCryptoProvider);
            TryDelete(name, CngProvider.MicrosoftSoftwareKeyStorageProvider);
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            foreach (var open in _open.Values)
            {
                open.Dispose();
            }

            _open.Clear();
        }
    }

    private LoadedDeviceKey OpenOrReplace(string name, CngProvider provider)
    {
        var opened = TryOpen(name, provider);
        if (opened is not null)
        {
            _open[name] = opened;
            return new LoadedDeviceKey(opened, false);
        }

        var replaced = Replace(name, provider);
        _open[name] = replaced;
        return new LoadedDeviceKey(replaced, true);
    }

    private static CngDeviceKey CreateFresh(string name, KeyPresence platform)
    {
        if (platform != KeyPresence.Unavailable)
        {
            try
            {
                return Adopt(CreateWith(name, CngProvider.MicrosoftPlatformCryptoProvider));
            }
            catch (CryptographicException ex) when (IsProviderUnavailable(ex))
            {
            }
        }

        return Adopt(CreateWith(name, CngProvider.MicrosoftSoftwareKeyStorageProvider));
    }

    private static CngDeviceKey Replace(string name, CngProvider provider)
    {
        try
        {
            return Adopt(CreateWith(name, provider));
        }
        catch (CryptographicException ex) when (ex.HResult == NteExists)
        {
            TryDelete(name, provider);
            return Adopt(CreateWith(name, provider));
        }
    }

    private static CngDeviceKey Adopt(CngKey key)
    {
        try
        {
            return new CngDeviceKey(key);
        }
        catch
        {
            key.Dispose();
            throw;
        }
    }

    private static CngKey CreateWith(string name, CngProvider provider)
    {
        var parameters = new CngKeyCreationParameters
        {
            ExportPolicy = CngExportPolicies.None,
            KeyCreationOptions = CngKeyCreationOptions.OverwriteExistingKey,
            KeyUsage = CngKeyUsages.Signing,
            Provider = provider,
            UIPolicy = new CngUIPolicy(CngUIProtectionLevels.None),
        };
        return CngKey.Create(CngAlgorithm.ECDsaP256, name, parameters);
    }

    private static CngDeviceKey? TryOpen(string name, CngProvider provider)
    {
        try
        {
            return Adopt(CngKey.Open(name, provider, CngKeyOpenOptions.UserKey | CngKeyOpenOptions.Silent));
        }
        catch (CryptographicException ex) when (!IsTransient(ex))
        {
            return null;
        }
    }

    private static KeyPresence Probe(string name, CngProvider provider)
    {
        try
        {
            return CngKey.Exists(name, provider, CngKeyOpenOptions.UserKey) ? KeyPresence.Present : KeyPresence.Absent;
        }
        catch (CryptographicException ex) when (IsProviderUnavailable(ex))
        {
            return KeyPresence.Unavailable;
        }
    }

    private static bool IsProviderUnavailable(CryptographicException ex) => ex.HResult is NteBadProvider or NteBadProvType or NteProvTypeNotDef or NteProviderDllFail or NteProvDllNotFound or NteNotSupported or NteDeviceNotFound;

    private static bool IsTransient(CryptographicException ex) => ex.HResult is NteNoMemory or NteSysError or NteDeviceNotReady;

    private static void TryDelete(string name, CngProvider provider)
    {
        try
        {
            if (!CngKey.Exists(name, provider, CngKeyOpenOptions.UserKey))
            {
                return;
            }

            using var key = CngKey.Open(name, provider, CngKeyOpenOptions.UserKey | CngKeyOpenOptions.Silent);
            key.Delete();
        }
        catch (CryptographicException)
        {
        }
    }

    private static string KeyName(string canonical)
    {
        var hash = SyncCrypto.Hex(SyncCrypto.Sha256(Encoding.UTF8.GetBytes(canonical)));
        return "Yank.SyncDevice." + hash[..32];
    }

    private enum KeyPresence
    {
        Absent,
        Present,
        Unavailable,
    }
}

internal sealed class CngDeviceKey : IDeviceKey, IDisposable
{
    private readonly CngKey _key;
    private readonly object _gate = new();
    private bool _disposed;

    public CngDeviceKey(CngKey key)
    {
        _key = key;
        var point = PublicPoint(key);
        X = point.X;
        Y = point.Y;
    }

    public byte[] X { get; }
    public byte[] Y { get; }

    public byte[] Sign(byte[] message)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            using var ecdsa = new ECDsaCng(_key);
            var signature = ecdsa.SignData(message, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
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
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            _key.Dispose();
        }
    }

    private static (byte[] X, byte[] Y) PublicPoint(CngKey key)
    {
        using var ecdsa = new ECDsaCng(key);
        var point = ecdsa.ExportParameters(false).Q;
        return (DeviceKeyCoordinates.Fixed32(point.X), DeviceKeyCoordinates.Fixed32(point.Y));
    }
}
