// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Yank.Windows;

internal sealed class ProtectedGrantStore : IGrantStore
{
    private const string KeyPrefix = "sync.grant.";
    private const string HeaderPrefix = "sync.headers.";

    private readonly YankDatabase _database;
    private readonly object _gate = new();
    private long _generation;

    public ProtectedGrantStore(YankDatabase database)
    {
        _database = database;
    }

    public long Generation
    {
        get
        {
            lock (_gate)
            {
                return _generation;
            }
        }
    }

    public void EndAccount()
    {
        lock (_gate)
        {
            _generation++;
            DeleteAllUnlocked(includeHeaders: true);
        }
    }

    public IReadOnlyList<SyncRequestHeader> LoadHeaders(string server)
    {
        lock (_gate)
        {
            var stored = _database.GetSetting(HeaderPrefix + ServerKey(server));
            if (string.IsNullOrEmpty(stored))
            {
                return [];
            }

            var plain = Secrets.Unprotect(stored);
            try
            {
                var headers = JsonSerializer.Deserialize<SyncRequestHeader[]>(plain) ?? [];
                SyncRequestHeader.Validate(headers);
                return headers;
            }
            catch (Exception ex) when (ex is JsonException or FormatException)
            {
                throw new InvalidOperationException("Windows could not read the saved headers.");
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
            }
        }
    }

    public void SaveHeaders(string server, IReadOnlyList<SyncRequestHeader> headers)
    {
        SyncRequestHeader.Validate(headers);
        var key = HeaderPrefix + ServerKey(server);
        lock (_gate)
        {
            if (headers.Count == 0)
            {
                _database.DeleteSetting(key);
                return;
            }

            var json = JsonSerializer.SerializeToUtf8Bytes(headers);
            try
            {
                _database.SetSetting(key, Secrets.Protect(json));
            }
            finally
            {
                CryptographicOperations.ZeroMemory(json);
            }
        }
    }

    public SyncGrant? Load(string server, byte[] accountId)
    {
        _database.DeleteSetting(AccountOnlyGrantKey(accountId));
        var key = SettingKey(server, accountId);
        var stored = _database.GetSetting(key);
        if (string.IsNullOrEmpty(stored))
        {
            return null;
        }

        try
        {
            var plain = Secrets.Unprotect(stored);
            try
            {
                return Decode(server, accountId, plain);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
            }
        }
        catch (Exception ex) when (ex is InvalidOperationException or FormatException or JsonException or CryptographicException)
        {
            _database.DeleteSetting(key);
            return null;
        }
    }

    public void Save(SyncGrant grant, long generation)
    {
        var canonical = ServerAddress.Canonical(grant.Server);
        if (grant.Thumbprint.Length != SyncCrypto.KeySize)
        {
            throw new ArgumentException("A device key thumbprint is 32 bytes.", nameof(grant));
        }

        var json = JsonSerializer.SerializeToUtf8Bytes(new StoredGrant
        {
            Server = canonical,
            Thumbprint = SyncCrypto.Hex(grant.Thumbprint),
            AccessToken = grant.AccessToken,
            ExpiresAt = grant.ExpiresAt,
            RefreshToken = grant.RefreshToken,
            GrantId = grant.GrantId,
            DeviceName = grant.DeviceName,
        });
        try
        {
            lock (_gate)
            {
                if (generation != _generation)
                {
                    return;
                }

                _database.SetSetting(SettingKey(canonical, grant.AccountId), Secrets.Protect(json));
                _database.DeleteSetting(AccountOnlyGrantKey(grant.AccountId));
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(json);
        }
    }

    public void Delete(string server, byte[] accountId)
    {
        _database.DeleteSetting(SettingKey(server, accountId));
        _database.DeleteSetting(AccountOnlyGrantKey(accountId));
    }

    public void DeleteForServer(string server)
    {
        var prefix = ServerPrefix(server);
        foreach (var (key, _) in _database.ListSettings())
        {
            if (key.StartsWith(prefix, StringComparison.Ordinal))
            {
                _database.DeleteSetting(key);
            }
        }
    }

    public void DeleteAll()
    {
        lock (_gate)
        {
            DeleteAllUnlocked();
        }
    }

    private void DeleteAllUnlocked(bool includeHeaders = false)
    {
        foreach (var (key, _) in _database.ListSettings())
        {
            if (key.StartsWith(KeyPrefix, StringComparison.Ordinal)
                || (includeHeaders && key.StartsWith(HeaderPrefix, StringComparison.Ordinal)))
            {
                _database.DeleteSetting(key);
            }
        }
    }

    private static SyncGrant Decode(string server, byte[] accountId, byte[] plain)
    {
        var canonical = ServerAddress.Canonical(server);
        var stored = JsonSerializer.Deserialize<StoredGrant>(plain) ?? throw new FormatException("The stored grant was empty.");
        if (stored.Server != canonical
            || string.IsNullOrEmpty(stored.Thumbprint)
            || string.IsNullOrEmpty(stored.AccessToken)
            || string.IsNullOrEmpty(stored.RefreshToken)
            || string.IsNullOrEmpty(stored.GrantId)
            || stored.DeviceName is null
            || !DeviceNames.IsValid(stored.DeviceName)
            || stored.ExpiresAt <= 0)
        {
            throw new FormatException("The stored grant was not valid.");
        }

        var thumbprint = SyncCrypto.FromHex(stored.Thumbprint);
        if (thumbprint.Length != SyncCrypto.KeySize || SyncCrypto.Hex(thumbprint) != stored.Thumbprint)
        {
            throw new FormatException("The stored grant was not valid.");
        }

        return new SyncGrant
        {
            AccountId = accountId.ToArray(),
            Server = canonical,
            Thumbprint = thumbprint,
            AccessToken = stored.AccessToken,
            ExpiresAt = stored.ExpiresAt,
            RefreshToken = stored.RefreshToken,
            GrantId = stored.GrantId,
            DeviceName = stored.DeviceName,
        };
    }

    private static string SettingKey(string server, byte[] accountId) => ServerPrefix(server) + DeviceNames.IdKey(accountId);

    private static string ServerPrefix(string server) => KeyPrefix + ServerKey(server) + ".";

    private static string ServerKey(string server) =>
        SyncCrypto.Hex(SyncCrypto.Sha256(Encoding.UTF8.GetBytes(ServerAddress.Canonical(server))));

    private static string AccountOnlyGrantKey(byte[] accountId) => KeyPrefix + DeviceNames.IdKey(accountId);

    private sealed class StoredGrant
    {
        public string? Server { get; set; }
        public string? Thumbprint { get; set; }
        public string? AccessToken { get; set; }
        public long ExpiresAt { get; set; }
        public string? RefreshToken { get; set; }
        public string? GrantId { get; set; }
        public string? DeviceName { get; set; }
    }
}
