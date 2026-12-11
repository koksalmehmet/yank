// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>Sync for the collections whose records are one JSON item, kept in the database as they travel: notices now, and the saved library.</summary>
public sealed partial class SyncEngine
{
    private const string NoticeDeletedKey = "deletedAt";

    /// <summary>How each JSON collection merges the local item with the remote one. A merge gives the same result whichever side is "local".</summary>
    private static readonly Dictionary<string, Func<JsonObject, JsonObject, JsonObject>> JsonCollections = new(StringComparer.Ordinal)
    {
        [ClipSync.Notices] = MergeNotice,
    };

    /// <summary>A deletion wins over the live copy, and the earlier of two deletions stands. Live copies are the same record.</summary>
    private static JsonObject MergeNotice(JsonObject local, JsonObject remote)
    {
        var localDeleted = local[NoticeDeletedKey] is JsonValue;
        var remoteDeleted = remote[NoticeDeletedKey] is JsonValue;
        if (localDeleted && remoteDeleted)
        {
            return local[NoticeDeletedKey]!.GetValue<long>() <= remote[NoticeDeletedKey]!.GetValue<long>() ? local : remote;
        }

        if (localDeleted)
        {
            return local;
        }

        return remoteDeleted ? remote : local;
    }

    private void ApplyRemoteJsonRecord(StoredRecord record)
    {
        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys, record.Collection, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        var remoteDigest = EnvelopeDigest(envelope.Item);
        var local = _database.FindJsonRecord(_scope, record.Collection, record.Id);
        var merged = envelope.Item;
        if (local is not null && JsonNode.Parse(local.Json) is JsonObject localItem)
        {
            merged = JsonCollections[record.Collection](localItem, envelope.Item);
        }

        var keepDirty = !string.Equals(EnvelopeDigest(merged), remoteDigest, StringComparison.Ordinal);
        _database.SaveJsonRecord(_scope, record.Collection, record.Id, CanonicalJson.Serialize(merged), keepDirty);
        _database.SaveSyncRecordState(_scope, record.Collection, record.Id, new SyncRecordState(record.Position, remoteDigest, "{}", "", ""));
    }

    private async Task<int> PushJsonRecordsAsync(ServerInfo info, List<string> issues, CancellationToken cancellationToken)
    {
        var pushed = 0;
        foreach (var collection in JsonCollections.Keys)
        {
            foreach (var row in _database.ListJsonRecords(_scope, collection, dirtyOnly: true))
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    if (await PushJsonRecordAsync(collection, row, info, cancellationToken).ConfigureAwait(false))
                    {
                        pushed++;
                    }
                }
                catch (Exception ex) when (IsItemLevelFailure(ex))
                {
                    issues.Add(collection + "/" + row.Id[..Math.Min(8, row.Id.Length)] + ": " + ex.Message);
                    MarkNeedsInventory();
                }
            }
        }

        return pushed;
    }

    private async Task<bool> PushJsonRecordAsync(string collection, JsonRecordRow row, ServerInfo info, CancellationToken cancellationToken)
    {
        var idBytes = SyncCrypto.FromHex(row.Id);
        var current = row;
        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            var item = JsonNode.Parse(current.Json) as JsonObject ?? throw new FormatException("A stored record is not a JSON object.");
            var envelopeBytes = new SyncRecordEnvelope(item, new Dictionary<string, SyncFileDescriptor>()).Encode();
            var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            var state = _database.GetSyncRecordState(_scope, collection, current.Id);
            if (state is not null && string.Equals(state.EnvelopeDigest, digest, StringComparison.Ordinal))
            {
                _database.MarkJsonRecordClean(_scope, collection, current.Id, current.Json);
                return false;
            }

            if (1 + SyncCrypto.PaddedLength(envelopeBytes.Length) + SyncCrypto.GcmTagSize > info.MaxRecordBytes)
            {
                throw new InvalidOperationException("A record is larger than the server allows.");
            }

            var salt = SyncCrypto.Random(SyncCrypto.KeySize);
            var ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, collection, idBytes, salt, envelopeBytes);
            ulong? basedOn = state is { RemotePosition: > 0 } ? state.RemotePosition : null;
            try
            {
                var position = await _client.PutRecord(collection, idBytes, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                _database.SaveSyncRecordState(_scope, collection, current.Id, new SyncRecordState(position, digest, "{}", "", ""));
                _database.MarkJsonRecordClean(_scope, collection, current.Id, current.Json);
                return true;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    _database.SaveSyncRecordState(_scope, collection, current.Id, new SyncRecordState(0, "", "{}", "", ""));
                    continue;
                }

                ApplyRemoteJsonRecord(ex.ConflictRecord);
                current = _database.FindJsonRecord(_scope, collection, current.Id) ?? current;
                if (!current.Dirty)
                {
                    return false;
                }
            }
        }

        throw new InvalidOperationException("Sync conflicted too many times.");
    }

    private static string EnvelopeDigest(JsonObject item) =>
        SyncCrypto.Hex(SyncCrypto.Sha256(new SyncRecordEnvelope(item, new Dictionary<string, SyncFileDescriptor>()).Encode()));

    /// <summary>The live notices that have not expired and are for this device or every device, newest first.</summary>
    public IReadOnlyList<Notice> LiveNotices(long nowMillis)
    {
        var own = SyncCrypto.Hex(_deviceId);
        var found = new List<Notice>();
        foreach (var row in _database.ListJsonRecords(_scope, ClipSync.Notices))
        {
            if (JsonNode.Parse(row.Json) is JsonObject item
                && !Notice.IsDeleted(item)
                && Notice.Decode(row.Id, item) is { } notice
                && !notice.IsExpired(nowMillis)
                && notice.IsAddressedTo(own))
            {
                found.Add(notice);
            }
        }

        return found.OrderByDescending(static notice => notice.CreatedAt).ToArray();
    }

    /// <summary>
    /// Waits up to <paramref name="waitSeconds"/> for the server to have something this device has not pulled. The server holds the
    /// request, so a change that arrives meanwhile is known at once.
    /// </summary>
    public Task<bool> WaitForChangeAsync(int waitSeconds, CancellationToken cancellationToken) =>
        _client.WaitForChange(_database.GetSyncAccountState(_scope).Bookmark, waitSeconds, cancellationToken);

    /// <summary>Replaces a notice with its deletion, which syncs and stays.</summary>
    public void DeleteNotice(string id) =>
        _database.SaveJsonRecord(_scope, ClipSync.Notices, id, CanonicalJson.Serialize(Notice.EncodeDeleted(NowMillis())), dirty: true);

    /// <summary>Every device deletes the expired notices it finds.</summary>
    private void ExpireNotices()
    {
        var now = NowMillis();
        foreach (var row in _database.ListJsonRecords(_scope, ClipSync.Notices))
        {
            if (JsonNode.Parse(row.Json) is JsonObject item
                && !Notice.IsDeleted(item)
                && Notice.Decode(row.Id, item) is { } notice
                && notice.IsExpired(now))
            {
                DeleteNotice(row.Id);
            }
        }
    }

    /// <summary>
    /// Writes a notice to the account and, for an alert, sends it sealed to each of the person's phones.
    /// Returns how many phones were asked to show it.
    /// </summary>
    public async Task<int> SendNoticeAsync(Notice notice, bool alertPhones, CancellationToken cancellationToken)
    {
        _database.SaveJsonRecord(_scope, ClipSync.Notices, notice.Id, CanonicalJson.Serialize(notice.Encode()), dirty: true);
        var info = await _client.Info(cancellationToken).ConfigureAwait(false);
        var row = _database.FindJsonRecord(_scope, ClipSync.Notices, notice.Id)!;
        await PushJsonRecordAsync(ClipSync.Notices, row, info, cancellationToken).ConfigureAwait(false);
        return alertPhones && info.PushesNotices ? await AlertPhonesAsync(notice, info, cancellationToken).ConfigureAwait(false) : 0;
    }

    /// <summary>
    /// The other devices the server lists, on an account that approves its devices; null on any other account. A removed
    /// device stays in the encrypted device list, so only the server's list says who may still be sent a notice.
    /// </summary>
    private async Task<IReadOnlyList<ServerDevice>?> ApprovedOtherDevicesAsync(ServerInfo info, CancellationToken cancellationToken)
    {
        if (!info.RotatesKeys || !info.ListsDevices)
        {
            return null;
        }

        var list = await _client.ListDevices(cancellationToken).ConfigureAwait(false);
        return list.Gated ? list.Devices.Where(static device => !device.Current).ToArray() : null;
    }

    /// <summary>A device is matched by the hash of its pairing request or by the reference it set itself.</summary>
    private static bool IsListed(SyncDeviceRecord device, IReadOnlyList<ServerDevice> listed)
    {
        var requestHash = device.RequestHash is null ? null : SyncCrypto.Base64Url(device.RequestHash);
        var reference = SyncCrypto.Base64Url(KeyChain.DeviceRef(device.Id));
        return listed.Any(entry => entry.RequestHash is not null
            && (string.Equals(entry.RequestHash, requestHash, StringComparison.Ordinal)
                || string.Equals(entry.RequestHash, reference, StringComparison.Ordinal)));
    }

    private async Task<int> AlertPhonesAsync(Notice notice, ServerInfo info, CancellationToken cancellationToken)
    {
        var approved = await ApprovedOtherDevicesAsync(info, cancellationToken).ConfigureAwait(false);
        var now = PushMessages.NowSeconds();
        var expires = Math.Min(notice.Expires / 1000, now + (long)Notice.AlertLifetime.TotalSeconds);
        var own = SyncCrypto.Hex(_deviceId);
        var sent = 0;
        foreach (var (deviceHex, json) in _database.ListDeviceRecords(_scope))
        {
            if (string.Equals(deviceHex, own, StringComparison.OrdinalIgnoreCase)
                || (notice.To is not null && !string.Equals(notice.To, deviceHex, StringComparison.OrdinalIgnoreCase))
                || JsonNode.Parse(json) is not JsonObject item)
            {
                continue;
            }

            var device = SyncDeviceRecord.DecodeItem(deviceHex, item, new Dictionary<string, SyncFileDescriptor>());
            if (device.PushHandle is null || device.Platform is not ("iOS" or "android") || (approved is not null && !IsListed(device, approved)))
            {
                continue;
            }

            try
            {
                var payload = PushMessages.SealNotice(_client.Keys, device.Id, notice.Type, notice.Title ?? "", notice.Body ?? "", SyncCrypto.FromHex(notice.Id), expires, now);
                await _client.PushNotice(device.PushHandle, payload, cancellationToken).ConfigureAwait(false);
                sent++;
            }
            catch (Exception ex) when (IsItemLevelFailure(ex))
            {
                _onError?.Invoke("NoticePush", ex);
            }
        }

        return sent;
    }

    private static long NowMillis() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
}
