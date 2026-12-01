// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;

namespace Yank.Core;

public sealed class SyncGrant
{
    public required byte[] AccountId { get; init; }
    public required string Server { get; init; }
    public required byte[] Thumbprint { get; init; }
    public required string AccessToken { get; init; }
    public required long ExpiresAt { get; init; }
    public required string RefreshToken { get; init; }
    public required string GrantId { get; init; }
    public required string DeviceName { get; init; }
}

public interface IGrantStore
{
    long Generation { get; }
    void EndAccount();
    SyncGrant? Load(string server, byte[] accountId);
    void Save(SyncGrant grant, long generation);
    void Delete(string server, byte[] accountId);
    void DeleteForServer(string server);
    void DeleteAll();
}

public sealed class MemoryGrantStore : IGrantStore
{
    private readonly Dictionary<string, SyncGrant> _grants = new(StringComparer.Ordinal);
    private readonly object _gate = new();
    private long _generation;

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
            _grants.Clear();
        }
    }

    public SyncGrant? Load(string server, byte[] accountId)
    {
        var key = Key(server, accountId);
        lock (_gate)
        {
            return _grants.TryGetValue(key, out var grant) ? grant : null;
        }
    }

    public void Save(SyncGrant grant, long generation)
    {
        var key = Key(grant.Server, grant.AccountId);
        lock (_gate)
        {
            if (generation != _generation)
            {
                return;
            }

            _grants[key] = grant;
        }
    }

    public void Delete(string server, byte[] accountId)
    {
        lock (_gate)
        {
            _grants.Remove(Key(server, accountId));
        }
    }

    public void DeleteForServer(string server)
    {
        var prefix = ServerAddress.Canonical(server) + "|";
        lock (_gate)
        {
            foreach (var key in _grants.Keys.Where(key => key.StartsWith(prefix, StringComparison.Ordinal)).ToArray())
            {
                _grants.Remove(key);
            }
        }
    }

    public void DeleteAll()
    {
        lock (_gate)
        {
            _grants.Clear();
        }
    }

    private static string Key(string server, byte[] accountId) => ServerAddress.Canonical(server) + "|" + DeviceNames.IdKey(accountId);
}

public static class DeviceNames
{
    public const int MaxBytes = 64;
    public const string Fallback = "Windows";

    public static string Normalize(string? preferred)
    {
        var text = string.IsNullOrWhiteSpace(preferred) ? Environment.MachineName : preferred.Trim();
        var cleaned = WithoutControls(text);
        if (IsValid(cleaned))
        {
            return cleaned;
        }

        var truncated = Truncate(cleaned);
        return IsValid(truncated) ? truncated : Fallback;
    }

    public static bool IsValid(string name)
    {
        var bytes = Encoding.UTF8.GetByteCount(name);
        if (bytes < 1 || bytes > MaxBytes)
        {
            return false;
        }

        foreach (var rune in name.EnumerateRunes())
        {
            if (rune.Value < 0x20 || rune.Value == 0x7f)
            {
                return false;
            }
        }

        return true;
    }

    public static string IdKey(byte[] accountId)
    {
        if (accountId.Length != SyncCrypto.IdSize)
        {
            throw new ArgumentException("An account id is 16 bytes.", nameof(accountId));
        }

        return SyncCrypto.Hex(accountId);
    }

    private static string WithoutControls(string text)
    {
        var builder = new StringBuilder(text.Length);
        foreach (var rune in text.EnumerateRunes())
        {
            if (rune.Value >= 0x20 && rune.Value != 0x7f)
            {
                builder.Append(rune.ToString());
            }
        }

        return builder.ToString().Trim();
    }

    private static string Truncate(string text)
    {
        var builder = new StringBuilder();
        var used = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            var next = Encoding.UTF8.GetByteCount(rune.ToString());
            if (used + next > MaxBytes)
            {
                break;
            }

            builder.Append(rune.ToString());
            used += next;
        }

        return builder.ToString();
    }
}
