// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>
/// Sync for the saved library. A record is one saved item with the files it names (a page's text, a meeting's transcript, a
/// file's content). Files are sealed and uploaded before the record that names them is written. They are downloaded when the
/// person opens the item, so a large file crosses the network only when it is wanted.
/// </summary>
public sealed partial class SyncEngine
{
    public const string VoiceMemoUploadTooLarge = "This voice memo exceeds your server’s file limit. It stays on this PC.";

    private const string PageTextAttachment = "page.txt";

    private SavedLibrary? _saved;

    private SavedLibrary Saved => _saved ??= new SavedLibrary(_database, _deviceName);

    private void ApplyRemoteSavedRecord(StoredRecord record)
    {
        var idBytes = SyncCrypto.FromHex(record.Id);
        var plain = Sealing.OpenRecord(_client.Keys, record.Collection, idBytes, record.Salt, record.Ciphertext);
        var envelope = SyncRecordEnvelope.Decode(plain);
        var remoteDigest = SyncCrypto.Hex(SyncCrypto.Sha256(envelope.Encode()));
        _database.SaveSyncRecordState(_scope, record.Collection, record.Id, new SyncRecordState(record.Position, remoteDigest, SyncRecordEnvelope.SerializeDescriptors(envelope.Files), "", ""));
        if (envelope.Item[SavedRecord.ItemKey] is not JsonObject item || SavedRecord.FromItem(record.Id, item) is not { } remote)
        {
            return;
        }

        var local = Saved.Find(record.Id);
        var merged = local is null ? remote : SavedRecord.Reconcile(local, remote);
        Saved.PutMerged(merged, dirty: !merged.SameAs(remote));
        if (merged.IsDeleted)
        {
            Saved.Files.Remove(record.Id);
            return;
        }

        // The account's copy of a file is the one that counts. A copy this device holds of an older one is of no use.
        foreach (var (name, descriptor) in envelope.Files)
        {
            Saved.Files.KeepOnly(record.Id, name, SyncCrypto.Hex(descriptor.Sha256));
        }
    }

    /// <summary>Takes a note or a page the browser extension sent through the inbox into the library.</summary>
    private InboxOutcome ImportSavedFromInbox(byte[] itemId, InboxPlain plain)
    {
        var id = SyncCrypto.Hex(itemId);
        var whenMs = (plain.ReceivedAt > 0 ? plain.ReceivedAt : DateTimeOffset.UtcNow.ToUnixTimeSeconds()) * 1000L;
        if (string.IsNullOrWhiteSpace(plain.Text) || plain.Attachments.Count > 1)
        {
            throw new UnimportableInboxItemException("A save item needs text and at most one attachment.");
        }

        if (plain.Save == SyncClient.InboxSaveNote)
        {
            return Saved.ImportNote(id, plain.Text, whenMs) ? InboxOutcome.Created : InboxOutcome.Already;
        }

        if (!SavedLibrary.IsWebAddress(plain.Text.Trim()))
        {
            throw new UnimportableInboxItemException("The page to save has no web address that fits.");
        }

        // Readable text that is not the page text file, or is too big, is left out: the page is kept by its address alone.
        string? text = null;
        if (plain.Attachments.Count == 1
            && plain.Attachments[0] is { Name: PageTextAttachment } readable
            && readable.Data.Length <= SavedRecord.MaxPageTextBytes)
        {
            text = Encoding.UTF8.GetString(readable.Data);
        }

        return Saved.ImportPage(id, plain.Text, plain.Title ?? "", text, whenMs) ? InboxOutcome.Created : InboxOutcome.Already;
    }

    private async Task<int> PushSavedAsync(ServerInfo info, List<string> issues, CancellationToken cancellationToken)
    {
        var pushed = 0;
        foreach (var row in _database.ListJsonRecords(SavedLibrary.Scope, SavedRecord.Collection))
        {
            if (!row.Dirty && _database.GetSyncRecordState(_scope, SavedRecord.Collection, row.Id) is not null)
            {
                continue;
            }

            cancellationToken.ThrowIfCancellationRequested();
            try
            {
                if (await PushSavedRecordAsync(row.Id, info, cancellationToken).ConfigureAwait(false))
                {
                    pushed++;
                }
            }
            catch (Exception ex) when (IsItemLevelFailure(ex))
            {
                issues.Add("Saved " + row.Id[..8] + ": " + ex.Message);
                MarkNeedsInventory();
            }
        }

        return pushed;
    }

    private async Task<bool> PushSavedRecordAsync(string id, ServerInfo info, CancellationToken cancellationToken)
    {
        var idBytes = SyncCrypto.FromHex(id);
        for (var attempt = 0; attempt < MaxConflictAttempts; attempt++)
        {
            if (Saved.Find(id) is not { } record)
            {
                return false;
            }

            var state = _database.GetSyncRecordState(_scope, SavedRecord.Collection, id);
            var agreed = SyncRecordEnvelope.DeserializeDescriptors(state?.FilesJson ?? "{}");
            var pending = PendingUpload.Deserialize(state?.PendingJson, _onError);
            var uploaded = new HashSet<string>(pending?.UploadedFileIds ?? [], StringComparer.Ordinal);
            var staged = pending?.Files ?? new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);

            var target = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
            var toUpload = new List<(SavedFile File, SyncFileDescriptor Descriptor)>();
            foreach (var name in record.FileNames.OrderBy(static name => name, Utf8StringComparer.Instance))
            {
                var local = Saved.Files.Find(id, name);
                if (local is null)
                {
                    target[name] = agreed.TryGetValue(name, out var held)
                        ? held
                        : throw new InvalidOperationException("The content of this item is missing on this device.");
                    continue;
                }

                var sha = SyncCrypto.FromHex(local.Sha256);
                if (agreed.TryGetValue(name, out var known) && known.MatchesContent(local.Length, sha))
                {
                    target[name] = known;
                }
                else if (staged.TryGetValue(name, out var reused) && reused.MatchesContent(local.Length, sha))
                {
                    target[name] = reused;
                    if (!uploaded.Contains(reused.IdHex))
                    {
                        toUpload.Add((local, reused));
                    }
                }
                else
                {
                    var descriptor = new SyncFileDescriptor(
                        SyncCrypto.Random(SyncCrypto.IdSize),
                        SyncCrypto.Random(SyncCrypto.KeySize),
                        (ulong)local.Length,
                        (ulong)SyncCrypto.FileChunkCount(local.Length),
                        sha);
                    target[name] = descriptor;
                    toUpload.Add((local, descriptor));
                }
            }

            foreach (var (file, _) in toUpload)
            {
                if (file.Length > info.MaxFileBytes || SyncCrypto.FileSealedSize(file.Length) > info.MaxFileBytes)
                {
                    throw new InvalidOperationException(record.Kind == SavedRecord.KindVoice
                        ? VoiceMemoUploadTooLarge
                        : "This file is larger than your server allows.");
                }
            }

            var removed = UnreferencedFileIds(agreed.Values.Select(static d => d.IdHex).Concat(uploaded), target);
            await CancelAbandonedUploadsAsync(staged.Values.Select(static d => d.IdHex).Where(fileId => !uploaded.Contains(fileId)), target, cancellationToken).ConfigureAwait(false);
            var envelopeBytes = new SyncRecordEnvelope(record.ToEnvelopeItem(), target).Encode();
            var digest = SyncCrypto.Hex(SyncCrypto.Sha256(envelopeBytes));
            var uploadedJson = CanonicalJson.Serialize(record.ToEnvelopeItem());
            if (state is not null && string.Equals(state.EnvelopeDigest, digest, StringComparison.Ordinal))
            {
                CommitSavedUpload(id, uploadedJson, state.RemotePosition, digest, target, removed);
                return false;
            }

            if (1 + SyncCrypto.PaddedLength(envelopeBytes.Length) + SyncCrypto.GcmTagSize > info.MaxRecordBytes)
            {
                throw new InvalidOperationException("This item is larger than your server allows.");
            }

            var salt = SyncCrypto.Random(SyncCrypto.KeySize);
            var ciphertext = Sealing.SealRecord(_client.Keys.DataKey, _client.Keys.AccountId, SavedRecord.Collection, idBytes, salt, envelopeBytes);
            if (ciphertext.Length > info.MaxRecordBytes)
            {
                throw new InvalidOperationException("This item is larger than your server allows.");
            }

            var carried = new PendingUpload("", "", "", target, [.. uploaded]);
            if (toUpload.Count > 0)
            {
                SavePending(SavedRecord.Collection, id, state, carried);
            }

            foreach (var (file, descriptor) in toUpload)
            {
                try
                {
                    await _client.UploadFile(
                        descriptor.IdHex,
                        offset => SealedFileStream.At(new FileStream(file.Path, FileMode.Open, FileAccess.Read, FileShare.Read), file.Length, descriptor.Id, descriptor.Key, offset),
                        SyncCrypto.FileSealedSize(file.Length),
                        info.ResumableUpload,
                        cancellationToken).ConfigureAwait(false);
                }
                catch (SyncException ex) when (ex.Status == 409)
                {
                    var rest = target.Where(pair => pair.Value.IdHex != descriptor.IdHex).ToDictionary(static pair => pair.Key, static pair => pair.Value, StringComparer.Ordinal);
                    SavePending(SavedRecord.Collection, id, _database.GetSyncRecordState(_scope, SavedRecord.Collection, id), carried with { Files = rest });
                    throw new InvalidOperationException("Your server already holds a different file with this id.", ex);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                {
                    throw new InvalidOperationException("A file of this item could not be read: " + ex.Message, ex);
                }

                uploaded.Add(descriptor.IdHex);
                carried = carried with { UploadedFileIds = [.. uploaded] };
                SavePending(SavedRecord.Collection, id, _database.GetSyncRecordState(_scope, SavedRecord.Collection, id), carried);
            }

            ulong? basedOn = state is { RemotePosition: > 0 } ? state.RemotePosition : null;
            try
            {
                var position = await _client.PutRecord(SavedRecord.Collection, idBytes, salt, ciphertext, basedOn, cancellationToken).ConfigureAwait(false);
                CommitSavedUpload(id, uploadedJson, position, digest, target, removed);
                return true;
            }
            catch (SyncException ex) when (ex.Status == 412)
            {
                if (ex.ConflictRecord is null)
                {
                    // The record is gone from the account, so its files are released only after this device writes it again.
                    uploaded.UnionWith(agreed.Values.Select(static d => d.IdHex));
                    var reset = new SyncRecordState(0, "", "{}", (carried with { UploadedFileIds = [.. uploaded] }).Serialize(), "");
                    _database.SaveSyncRecordState(_scope, SavedRecord.Collection, id, reset);
                    continue;
                }

                if (ex.ConflictRecord.Position > (basedOn ?? 0)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Salt, salt)
                    && SyncCrypto.FixedTimeEquals(ex.ConflictRecord.Ciphertext, ciphertext))
                {
                    CommitSavedUpload(id, uploadedJson, ex.ConflictRecord.Position, digest, target, removed);
                    return true;
                }

                ApplyRemoteSavedRecord(ex.ConflictRecord);
                if (_database.FindJsonRecord(SavedLibrary.Scope, SavedRecord.Collection, id) is not { Dirty: true })
                {
                    return false;
                }
            }
        }

        throw new InvalidOperationException("Sync conflicted too many times.");
    }

    private async Task CancelAbandonedUploadsAsync(IEnumerable<string> pendingIds, IReadOnlyDictionary<string, SyncFileDescriptor> kept, CancellationToken cancellationToken)
    {
        foreach (var fileId in UnreferencedFileIds(pendingIds, kept))
        {
            try
            {
                await _client.CancelUpload(fileId, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _onError?.Invoke("FileCleanup", ex);
            }
        }
    }

    private void CommitSavedUpload(string id, string uploadedJson, ulong position, string digest, IReadOnlyDictionary<string, SyncFileDescriptor> files, IEnumerable<string> removedFileIds)
    {
        foreach (var fileId in removedFileIds)
        {
            _database.AddFileRemoval(_scope, fileId);
        }

        _database.SaveSyncRecordState(_scope, SavedRecord.Collection, id, new SyncRecordState(position, digest, SyncRecordEnvelope.SerializeDescriptors(files), "", ""));
        _database.MarkJsonRecordClean(SavedLibrary.Scope, SavedRecord.Collection, id, uploadedJson);
    }

    /// <summary>
    /// Makes the content of a saved item available on this device, downloading it from the account when it is not here yet.
    /// A download that was cut off continues from where it stopped. Returns null when the item has no such content.
    /// </summary>
    public async Task<SavedFile?> EnsureSavedFileAsync(string id, string name, CancellationToken cancellationToken)
    {
        var state = _database.GetSyncRecordState(_scope, SavedRecord.Collection, id);
        if (!SyncRecordEnvelope.DeserializeDescriptors(state?.FilesJson ?? "{}").TryGetValue(name, out var descriptor))
        {
            return Saved.Files.Find(id, name);
        }

        var sha = SyncCrypto.Hex(descriptor.Sha256);
        if (Saved.Files.Find(id, name, sha) is { } have)
        {
            return have;
        }

        var part = Saved.Files.PartPath(id, name, sha);
        var info = await _client.Info(cancellationToken).ConfigureAwait(false);
        if (descriptor.Length > (ulong)info.MaxFileBytes || SyncCrypto.FileSealedSize((long)descriptor.Length) > info.MaxFileBytes)
        {
            throw new InvalidOperationException("This file is larger than your server allows.");
        }

        var sealedLength = SyncCrypto.FileSealedSize((long)descriptor.Length);
        if (!File.Exists(part) || new FileInfo(part).Length != sealedLength)
        {
            if (!await _client.DownloadFile(descriptor.IdHex, part, sealedLength, cancellationToken).ConfigureAwait(false))
            {
                throw new InvalidOperationException("Your server no longer has this file.");
            }
        }

        var opened = Saved.Files.NewIncomingPath(id);
        try
        {
            FileOpener.OpenToFile(descriptor.Id, descriptor.Key, part, opened, (long)descriptor.Length, descriptor.Sha256);
        }
        catch (CryptographicException)
        {
            File.Delete(part);
            throw;
        }

        File.Delete(part);
        return Saved.Files.Adopt(id, name, opened, sha, (long)descriptor.Length);
    }
}
