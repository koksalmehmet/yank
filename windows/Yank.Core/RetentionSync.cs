// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>The one "Keep clips for" choice. A choice is a number of days; zero keeps clips until they are deleted.</summary>
public static class KeepFor
{
    public const string DaysKey = "history.retentionDays";
    public const string ChosenAtKey = "history.retentionChosenAt";
    public const int MinutesPerDay = 1_440;

    // The largest history limit that builds before "Keep clips for" understand. The count limit is no longer chosen.
    public const int PublishedHistoryLimit = 1000;

    public static IReadOnlyList<int> Choices { get; } = [7, 30, 90, 365, 0];

    private static readonly long[] KnownHistoryLimits = [100, 500, 1000];

    /// <summary>The shortest choice that keeps at least the window another device or an older build synced.</summary>
    public static int DaysFromMinutes(long minutes)
    {
        if (minutes <= 0)
        {
            return 0;
        }

        foreach (var days in Choices)
        {
            if (days > 0 && (long)days * MinutesPerDay >= minutes)
            {
                return days;
            }
        }

        return 0;
    }

    public static bool IsKnownHistoryLimit(long limit) => KnownHistoryLimits.Contains(limit);

    private static long LegacyDays(long minutes) => (minutes + MinutesPerDay - 1) / MinutesPerDay;

    /// <summary>The window a settings record names, or null when it carries no opinion.</summary>
    public static long? MinutesOf(long? retentionMinutes, long? retentionDays)
    {
        if (retentionDays is not { } days || days < 0)
        {
            return null;
        }

        return retentionMinutes is { } minutes && minutes >= 0 && LegacyDays(minutes) == days
            ? minutes
            : days * MinutesPerDay;
    }
}

/// <summary>The synced settings record: one flat object with the choice and the time it was chosen.</summary>
public sealed record RetentionRecord(bool Readable, int? Days, long UpdatedAt, JsonObject Source)
{
    private static readonly HashSet<string> KnownKeys = ["historyLimit", "retentionMinutes", "retentionDays", "updatedAt"];

    public static JsonObject Encode(int days, long updatedAt, JsonObject? previous)
    {
        var item = new JsonObject
        {
            ["historyLimit"] = KeepFor.PublishedHistoryLimit,
            ["retentionMinutes"] = (long)days * KeepFor.MinutesPerDay,
            ["retentionDays"] = days,
            ["updatedAt"] = updatedAt,
        };

        if (previous is not null)
        {
            foreach (var pair in previous)
            {
                if (!KnownKeys.Contains(pair.Key))
                {
                    item[pair.Key] = pair.Value?.DeepClone();
                }
            }
        }

        return item;
    }

    public static RetentionRecord Decode(JsonObject item)
    {
        var updatedAt = item["updatedAt"]?.GetValue<long>() ?? throw new FormatException("The settings record is missing updatedAt.");
        var limit = item["historyLimit"]?.GetValue<long>() ?? throw new FormatException("The settings record is missing historyLimit.");
        var minutes = KeepFor.MinutesOf(item["retentionMinutes"]?.GetValue<long>(), item["retentionDays"]?.GetValue<long>());
        var days = minutes is { } value ? KeepFor.DaysFromMinutes(value) : (int?)null;
        return new RetentionRecord(KeepFor.IsKnownHistoryLimit(limit), days, updatedAt, item);
    }
}

public sealed partial class SyncEngine
{
    private const string RemoteRetentionKey = "sync.settingsRemote";

    private string RemoteRetentionSettingKey => RemoteRetentionKey + ":" + _scope;

    private long LocalRetentionChosenAt =>
        long.TryParse(_database.GetSetting(KeepFor.ChosenAtKey), NumberStyles.None, CultureInfo.InvariantCulture, out var at) ? at : 0;

    private RetentionRecord? LastRemoteRetention()
    {
        var json = _database.GetSetting(RemoteRetentionSettingKey);
        return json is not null && JsonNode.Parse(json) is JsonObject item ? RetentionRecord.Decode(item) : null;
    }

    /// <summary>Publishes the choice when it was made here after the record the server holds.</summary>
    public async Task<bool> PushRetentionAsync(ServerInfo info, CancellationToken cancellationToken)
    {
        var chosenAt = LocalRetentionChosenAt;
        if (chosenAt <= 0 || !int.TryParse(_database.GetSetting(KeepFor.DaysKey), NumberStyles.None, CultureInfo.InvariantCulture, out var days))
        {
            return false;
        }

        var idHex = SyncCrypto.Hex(ClipSync.FixedId);
        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            var remote = LastRemoteRetention();
            if (remote is not null && remote.UpdatedAt >= chosenAt)
            {
                return false;
            }

            var recordState = _database.GetSyncRecordState(_scope, ClipSync.Settings, idHex);
            var envelopeBytes = new SyncRecordEnvelope(RetentionRecord.Encode(days, chosenAt, remote?.Source), new Dictionary<string, SyncFileDescriptor>()).Encode();
            var envelopeDigest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            if (recordState is not null && string.Equals(recordState.EnvelopeDigest, envelopeDigest, StringComparison.Ordinal))
            {
                return false;
            }

            if (1 + SyncCrypto.PaddedLength(envelopeBytes.Length) + SyncCrypto.GcmTagSize > info.MaxRecordBytes)
            {
                throw new InvalidOperationException("Settings record exceeds the server record size limit.");
            }

            var salt = SyncCrypto.Random(SyncCrypto.KeySize);
            var ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, ClipSync.Settings, ClipSync.FixedId, salt, envelopeBytes);
            ulong? basedOn = recordState is { RemotePosition: > 0 } ? recordState.RemotePosition : null;
            try
            {
                var position = await _client.PutRecord(ClipSync.Settings, ClipSync.FixedId, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                _database.SaveSyncRecordState(_scope, ClipSync.Settings, idHex, new SyncRecordState(position, envelopeDigest, "{}", "", ""));
                return true;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    _database.SaveSyncRecordState(_scope, ClipSync.Settings, idHex, new SyncRecordState(0, "", "{}", "", ""));
                    continue;
                }

                ApplyRemoteRetention(ex.ConflictRecord);
            }
        }

        throw new InvalidOperationException("Settings sync conflicted too many times.");
    }

    /// <summary>A newer record from another device replaces the local choice and keeps its own time.</summary>
    private void ApplyRemoteRetention(StoredRecord record)
    {
        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys.DataKey, _client.Keys.AccountId, ClipSync.Settings, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        if (envelope.Files.Count != 0)
        {
            throw new FormatException("The settings record cannot carry files.");
        }

        var remote = RetentionRecord.Decode(envelope.Item);
        var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelope.Encode()));
        _database.SetSetting(RemoteRetentionSettingKey, CanonicalJson.Serialize(envelope.Item));
        if (remote is { Readable: true, Days: { } days } && remote.UpdatedAt > LocalRetentionChosenAt)
        {
            _database.SetSetting(KeepFor.DaysKey, days.ToString(CultureInfo.InvariantCulture));
            _database.SetSetting(KeepFor.ChosenAtKey, remote.UpdatedAt.ToString(CultureInfo.InvariantCulture));
        }

        _database.SaveSyncRecordState(_scope, ClipSync.Settings, record.Id, new SyncRecordState(record.Position, digest, "{}", "", ""));
    }
}
