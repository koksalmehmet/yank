// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

/// <summary>
/// Before a rotation of a full key chain drops the key after the first one, makes every record that opens only under
/// that key's data key open under the newest data key, which every approved device holds. Files are sealed under keys
/// inside their records, so they are not touched. The pass keeps no state: records already written back open under the
/// newest key and are skipped, so it can simply run again after a crash.
/// </summary>
public static class RecordReseal
{
    /// <summary>The position in the chain of the key that the next rotation drops.</summary>
    private const int DroppedPosition = 1;

    private const int ConflictStatus = 412;

    public static async Task RunAsync(SyncClient client, AccountKeys keys, CancellationToken cancellationToken)
    {
        if (keys.KeyCount != AccountKeys.MaxChainKeys)
        {
            throw new ArgumentException("Only a full key chain slides.", nameof(keys));
        }

        string? cursor = null;
        while (true)
        {
            var page = await client.ListRecords(cursor, cancellationToken).ConfigureAwait(false);
            foreach (var entry in page.Records)
            {
                var record = await client.GetRecord(entry.Collection, entry.Id, cancellationToken).ConfigureAwait(false);
                if (record is not null)
                {
                    await WriteBackAsync(client, keys, record, cancellationToken).ConfigureAwait(false);
                }
            }

            if (!page.More)
            {
                return;
            }

            cursor = page.Next;
        }
    }

    private static async Task WriteBackAsync(SyncClient client, AccountKeys keys, StoredRecord record, CancellationToken cancellationToken)
    {
        var id = SyncCrypto.FromHex(record.Id);
        if (Opens(keys.DataKey, keys, record, id, out _) || !Opens(keys.DataKeys[DroppedPosition], keys, record, id, out var json))
        {
            return;
        }

        var salt = SyncCrypto.Random(SyncCrypto.KeySize);
        var ciphertext = Sealing.SealRecord(keys.DataKey, keys.AccountId, record.Collection, id, salt, json);
        try
        {
            await client.PutRecord(record.Collection, id, salt, ciphertext, record.Position, cancellationToken).ConfigureAwait(false);
        }
        catch (SyncException ex) when (ex.Status == ConflictStatus)
        {
            // Another device wrote the record after it was read. The pass that runs just before the rotation sees the new version.
        }
    }

    private static bool Opens(byte[] dataKey, AccountKeys keys, StoredRecord record, byte[] id, out byte[] json)
    {
        try
        {
            json = Sealing.OpenRecord(dataKey, keys.AccountId, record.Collection, id, record.Salt, record.Ciphertext);
            return true;
        }
        catch (CryptographicException)
        {
            json = [];
            return false;
        }
    }
}
