// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text;
using Microsoft.Data.Sqlite;

namespace Yank.Core;

public sealed class ClipRecord
{
    public required string Id { get; init; }
    public required string Kind { get; set; }
    public required string Title { get; set; }
    public required string Body { get; set; }
    public string SourceApp { get; set; } = "";
    public long Created { get; set; }
    public long Changed { get; set; }
    public bool Pinned { get; set; }
    public long PinnedAt { get; set; }
    public bool Bookmarked { get; set; }
    public long BookmarkedAt { get; set; }
    public string TagsJson { get; set; } = "[]";
    public long TagsAt { get; set; }
    public bool Deleted { get; set; }
    public long DeletedAt { get; set; }
    public string FilePath { get; set; } = "";
    public byte[]? Image { get; set; }
    public byte[]? TextBlob { get; set; }
    public bool HasRichContent { get; set; }
    public string? OcrText { get; set; }
    public bool IsTruncated { get; set; }
    public int? OriginalSizeBytes { get; set; }
    public string? SearchIndex { get; set; }
    public string AiTagsJson { get; set; } = "[]";
    public string? AiTitle { get; set; }
    public long? AiEnrichedAt { get; set; }
    public string DeviceOrigin { get; set; } = "";
    public string DeviceName { get; set; } = "";
    public string? SourceJson { get; set; }
    public string? ExtrasJson { get; set; }
    public bool FromInbox { get; set; }
    public string InboxSource { get; set; } = "";
    public long LocalRevision { get; set; }
    public bool Dirty { get; set; }
    public string DirtyScope { get; set; } = "";

    public bool HasTextFile => TextBlob is { Length: > 0 };
    public bool HasImageFile => Image is { Length: > 0 };
    public string FullText => TextBlob is { Length: > 0 } ? Encoding.UTF8.GetString(TextBlob) : Body;

    public ClipRecord Clone() => new()
    {
        Id = Id,
        Kind = Kind,
        Title = Title,
        Body = Body,
        SourceApp = SourceApp,
        Created = Created,
        Changed = Changed,
        Pinned = Pinned,
        PinnedAt = PinnedAt,
        Bookmarked = Bookmarked,
        BookmarkedAt = BookmarkedAt,
        TagsJson = TagsJson,
        TagsAt = TagsAt,
        Deleted = Deleted,
        DeletedAt = DeletedAt,
        FilePath = FilePath,
        Image = Image is null ? null : (byte[])Image.Clone(),
        TextBlob = TextBlob is null ? null : (byte[])TextBlob.Clone(),
        HasRichContent = HasRichContent,
        OcrText = OcrText,
        IsTruncated = IsTruncated,
        OriginalSizeBytes = OriginalSizeBytes,
        SearchIndex = SearchIndex,
        AiTagsJson = AiTagsJson,
        AiTitle = AiTitle,
        AiEnrichedAt = AiEnrichedAt,
        DeviceOrigin = DeviceOrigin,
        DeviceName = DeviceName,
        SourceJson = SourceJson,
        ExtrasJson = ExtrasJson,
        FromInbox = FromInbox,
        InboxSource = InboxSource,
        LocalRevision = LocalRevision,
        Dirty = Dirty,
        DirtyScope = DirtyScope,
    };

    public void ApplyTombstone(long deletedAtMs)
    {
        Kind = "text";
        Title = "";
        Body = "";
        SourceApp = "";
        Created = deletedAtMs;
        Changed = deletedAtMs;
        Pinned = false;
        PinnedAt = 0;
        Bookmarked = false;
        BookmarkedAt = 0;
        TagsJson = "[]";
        TagsAt = 0;
        Deleted = true;
        DeletedAt = deletedAtMs;
        FilePath = "";
        Image = null;
        TextBlob = null;
        HasRichContent = false;
        OcrText = null;
        IsTruncated = false;
        OriginalSizeBytes = null;
        SearchIndex = null;
        AiTagsJson = "[]";
        AiTitle = null;
        AiEnrichedAt = null;
        DeviceOrigin = "";
        DeviceName = "";
        SourceJson = null;
        ExtrasJson = null;
        FromInbox = false;
        InboxSource = "";
    }
}

public sealed record ClipSummary(
    string Id,
    string Kind,
    string Title,
    string Body,
    string SourceApp,
    long Changed,
    bool Pinned,
    string FilePath,
    string? SearchIndex,
    string DeviceOrigin,
    string DeviceName);

/// <summary>Text items sync as snippets, link items as quicklinks. Both are Saved.</summary>
public enum SavedKind
{
    Text = 0,
    Link = 1,
}

public sealed class SnippetRecord
{
    public required string Id { get; init; }
    public SavedKind Kind { get; init; }
    public long CreatedAt { get; set; }
    public required string Name { get; set; }
    public long NameChangedAt { get; set; }
    public required string Body { get; set; }
    public long TextChangedAt { get; set; }
    public string Keyword { get; set; } = "";
    public long KeywordChangedAt { get; set; }
    public string Group { get; set; } = "";
    public long GroupChangedAt { get; set; }
    public bool Deleted { get; set; }
    public long DeletedChangedAt { get; set; }
    public string? ExtrasJson { get; set; }
    public long LocalRevision { get; set; }
    public bool Dirty { get; set; }
    public string DirtyScope { get; set; } = "";

    public SnippetRecord Clone() => new()
    {
        Id = Id,
        Kind = Kind,
        CreatedAt = CreatedAt,
        Name = Name,
        NameChangedAt = NameChangedAt,
        Body = Body,
        TextChangedAt = TextChangedAt,
        Keyword = Keyword,
        KeywordChangedAt = KeywordChangedAt,
        Group = Group,
        GroupChangedAt = GroupChangedAt,
        Deleted = Deleted,
        DeletedChangedAt = DeletedChangedAt,
        ExtrasJson = ExtrasJson,
        LocalRevision = LocalRevision,
        Dirty = Dirty,
        DirtyScope = DirtyScope,
    };

    public void ApplyTombstone(long deletedAtMs)
    {
        Name = "";
        Body = "";
        Keyword = "";
        Group = "";
        Deleted = true;
        DeletedChangedAt = deletedAtMs;
        ExtrasJson = null;
    }
}

public sealed class UsageRecord
{
    public required string Key { get; init; }
    public double Weight { get; set; }
    public long LastUsed { get; set; }
}

public sealed record JsonRecordRow(string Id, string Json, bool Dirty);

public sealed record SyncAccountState(ulong Bookmark, bool NeedsInventory, long LastInventory, bool InboxReady, bool DeviceRegistered, bool MarkerReady, bool InboxXWingSettled = false);

public sealed record SyncRecordState(ulong RemotePosition, string EnvelopeDigest, string FilesJson, string PendingJson, string RejectedDigest);

public sealed class YankDatabase : IDisposable
{
    public const int MaxImageBytes = 32 * 1024 * 1024;
    public const int MaxTextBytes = 16 * 1024 * 1024;

    private const string DeviceIdSettingKey = "sync.deviceId";

    private readonly SqliteConnection _connection;
    private readonly object _gate = new();

    /// <summary>Where the content of saved items is kept, next to the database.</summary>
    public string SavedFilesDirectory { get; }

    /// <summary>Where speech models and recordings are kept, next to the database.</summary>
    public string SpeechDirectory { get; }

    public YankDatabase(string path)
    {
        var directory = Path.GetDirectoryName(path);
        SavedFilesDirectory = Path.Combine(string.IsNullOrEmpty(directory) ? "." : directory, "saved");
        SpeechDirectory = Path.Combine(string.IsNullOrEmpty(directory) ? "." : directory, "speech");
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        var builder = new SqliteConnectionStringBuilder { DataSource = path, Mode = SqliteOpenMode.ReadWriteCreate };
        _connection = new SqliteConnection(builder.ToString());
        _connection.Open();
        using var pragma = _connection.CreateCommand();
        pragma.CommandText = "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;";
        pragma.ExecuteNonQuery();
        Create();
        PrunePhoneNotices(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    }

    public static string AccountScope(string serverOrigin, byte[] accountId) =>
        ServerAddress.Canonical(serverOrigin) + "|" + SyncCrypto.Hex(accountId);

    public byte[] DeviceId()
    {
        lock (_gate)
        {
            var existing = GetSetting(DeviceIdSettingKey);
            if (!string.IsNullOrEmpty(existing) && existing.Length == SyncCrypto.IdSize * 2 && existing.All(Uri.IsHexDigit))
            {
                return SyncCrypto.FromHex(existing);
            }

            var created = SyncCrypto.Random(SyncCrypto.IdSize);
            SetSetting(DeviceIdSettingKey, SyncCrypto.Hex(created));
            return created;
        }
    }

    public void SaveLocalClip(ClipRecord clip, string scope)
    {
        lock (_gate)
        {
            var existing = FindClipUnlocked(clip.Id);
            clip.LocalRevision = (existing?.LocalRevision ?? 0) + 1;
            clip.Dirty = clip.Kind != "files";
            clip.DirtyScope = clip.Dirty ? scope : "";
            UpsertClipUnlocked(clip);
        }
    }

    public ClipRecord? FindClip(string id)
    {
        lock (_gate)
        {
            return FindClipUnlocked(id);
        }
    }

    public IReadOnlyList<ClipSummary> ListLiveClips()
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                SELECT id, kind, title, body, source_app, changed, pinned, file_path, search_index, device_origin, device_name
                FROM clips
                WHERE deleted=0
                ORDER BY pinned DESC, changed DESC, created DESC
                """;
            using var reader = command.ExecuteReader();
            var clips = new List<ClipSummary>();
            while (reader.Read())
            {
                clips.Add(new ClipSummary(
                    reader.GetString(0),
                    reader.GetString(1),
                    reader.GetString(2),
                    reader.GetString(3),
                    reader.GetString(4),
                    reader.GetInt64(5),
                    reader.GetInt64(6) != 0,
                    reader.GetString(7),
                    reader.IsDBNull(8) ? null : reader.GetString(8),
                    reader.GetString(9),
                    reader.GetString(10)));
            }

            return clips;
        }
    }

    public bool HasLiveClips()
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT EXISTS(SELECT 1 FROM clips WHERE deleted=0)";
            return Convert.ToInt64(command.ExecuteScalar(), CultureInfo.InvariantCulture) != 0;
        }
    }

    public ClipRecord? FindLiveTextClip(string kind, string fullText)
    {
        var bytes = Encoding.UTF8.GetBytes(fullText);
        return FindLiveClip("""
            SELECT * FROM clips
            WHERE deleted=0 AND kind=$kind AND (
              (length(text_blob) = $length AND text_blob = $bytes)
              OR (coalesce(length(text_blob), 0) = 0 AND body = $text)
            )
            LIMIT 1
            """,
            command =>
            {
                command.Parameters.AddWithValue("$kind", kind);
                command.Parameters.AddWithValue("$length", bytes.Length);
                command.Parameters.AddWithValue("$bytes", bytes);
                command.Parameters.AddWithValue("$text", fullText);
            });
    }

    public ClipRecord? FindLiveImageClip(byte[] png) => FindLiveClip("""
        SELECT * FROM clips
        WHERE deleted=0 AND kind='image' AND length(image) = $length AND image = $png
        LIMIT 1
        """,
        command =>
        {
            command.Parameters.AddWithValue("$length", png.Length);
            command.Parameters.AddWithValue("$png", png);
        });

    public ClipRecord? FindLiveFileClip(string paths) => FindLiveClip("""
        SELECT * FROM clips
        WHERE deleted=0 AND kind='files' AND body = $paths
        LIMIT 1
        """,
        command => command.Parameters.AddWithValue("$paths", paths));

    private ClipRecord? FindLiveClip(string sql, Action<SqliteCommand> bind)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = sql;
            bind(command);
            using var reader = command.ExecuteReader();
            return reader.Read() ? ReadClip(reader) : null;
        }
    }

    public IReadOnlyList<ClipRecord> DirtyClips(string scope)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                SELECT * FROM clips
                WHERE dirty=1 AND kind <> 'files' AND (dirty_scope=$scope OR dirty_scope='')
                ORDER BY changed
                """;
            command.Parameters.AddWithValue("$scope", scope);
            using var reader = command.ExecuteReader();
            var clips = new List<ClipRecord>();
            while (reader.Read())
            {
                clips.Add(ReadClip(reader));
            }

            return clips;
        }
    }

    public int CountClipsOlderThan(long cutoffMs)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                SELECT COUNT(*) FROM clips
                WHERE deleted=0 AND pinned=0 AND bookmarked=0
                  AND (tags_json IS NULL OR tags_json='' OR tags_json='[]')
                  AND created < $cutoff
                """;
            command.Parameters.AddWithValue("$cutoff", cutoffMs);
            return Convert.ToInt32(command.ExecuteScalar(), CultureInfo.InvariantCulture);
        }
    }

    public int PruneOlderThan(long cutoffMs, string scope = "")
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                UPDATE clips
                SET kind='text', title='', body='', source_app='', changed=MAX(changed, created),
                    pinned=0, pinned_at=0, bookmarked=0, bookmarked_at=0, tags_json='[]', tags_at=0,
                    deleted=1, deleted_at=created, file_path='', image=NULL, text_blob=NULL,
                    has_rich_content=0, ocr_text=NULL, is_truncated=0, original_size_bytes=NULL,
                    search_index=NULL, ai_tags_json='[]', ai_title=NULL, ai_enriched_at=NULL,
                    device_origin='', device_name='', source_json=NULL, extras_json=NULL, from_inbox=0, inbox_source='',
                    local_revision=local_revision+1, dirty=1, dirty_scope=$scope
                WHERE deleted=0 AND pinned=0 AND bookmarked=0
                  AND (tags_json IS NULL OR tags_json='' OR tags_json='[]')
                  AND kind <> 'files' AND created < $cutoff
                """;
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$cutoff", cutoffMs);
            var tombstoned = command.ExecuteNonQuery();

            using var trimFiles = _connection.CreateCommand();
            trimFiles.CommandText = """
                DELETE FROM clips
                WHERE deleted=0 AND pinned=0 AND bookmarked=0
                  AND (tags_json IS NULL OR tags_json='' OR tags_json='[]')
                  AND kind='files' AND created < $cutoff
                """;
            trimFiles.Parameters.AddWithValue("$cutoff", cutoffMs);
            var deletedFiles = trimFiles.ExecuteNonQuery();
            return tombstoned + deletedFiles;
        }
    }

    public int ClearAllClips(string scope = "")
    {
        lock (_gate)
        {
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            using var command = _connection.CreateCommand();
            command.CommandText = """
                UPDATE clips
                SET kind='text', title='', body='', source_app='', created=$now, changed=$now,
                    pinned=0, pinned_at=0, bookmarked=0, bookmarked_at=0, tags_json='[]', tags_at=0,
                    deleted=1, deleted_at=$now, file_path='', image=NULL, text_blob=NULL,
                    has_rich_content=0, ocr_text=NULL, is_truncated=0, original_size_bytes=NULL,
                    search_index=NULL, ai_tags_json='[]', ai_title=NULL, ai_enriched_at=NULL,
                    device_origin='', device_name='', source_json=NULL, extras_json=NULL, from_inbox=0, inbox_source='',
                    local_revision=local_revision+1,
                    dirty=CASE WHEN $scope <> '' THEN 1 ELSE 0 END,
                    dirty_scope=$scope
                WHERE deleted=0 AND kind <> 'files'
                """;
            command.Parameters.AddWithValue("$now", now);
            command.Parameters.AddWithValue("$scope", scope);
            var tombstoned = command.ExecuteNonQuery();

            using var deleteFiles = _connection.CreateCommand();
            deleteFiles.CommandText = "DELETE FROM clips WHERE kind='files'";
            var deletedFiles = deleteFiles.ExecuteNonQuery();
            return tombstoned + deletedFiles;
        }
    }

    public void TrimHistory(int limit, string scope = "")
    {
        lock (_gate)
        {
            if (limit < 1)
            {
                throw new ArgumentOutOfRangeException(nameof(limit), "History keeps at least one clip.");
            }

            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            using var command = _connection.CreateCommand();
            command.CommandText = """
                UPDATE clips
                SET kind='text', title='', body='', source_app='', created=$now, changed=$now,
                    pinned=0, pinned_at=0, bookmarked=0, bookmarked_at=0, tags_json='[]', tags_at=0,
                    deleted=1, deleted_at=$now, file_path='', image=NULL, text_blob=NULL,
                    has_rich_content=0, ocr_text=NULL, is_truncated=0, original_size_bytes=NULL,
                    search_index=NULL, ai_tags_json='[]', ai_title=NULL, ai_enriched_at=NULL,
                    device_origin='', device_name='', source_json=NULL, extras_json=NULL, from_inbox=0, inbox_source='',
                    local_revision=local_revision+1, dirty=1, dirty_scope=$scope
                WHERE deleted=0 AND pinned=0 AND kind <> 'files' AND id NOT IN (
                  SELECT id FROM clips WHERE deleted=0 AND pinned=0 ORDER BY created DESC LIMIT $limit
                )
                """;
            command.Parameters.AddWithValue("$now", now);
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$limit", limit);
            command.ExecuteNonQuery();

            using var trimFiles = _connection.CreateCommand();
            trimFiles.CommandText = """
                DELETE FROM clips
                WHERE deleted=0 AND pinned=0 AND kind='files' AND id NOT IN (
                  SELECT id FROM clips WHERE deleted=0 AND pinned=0 ORDER BY created DESC LIMIT $limit
                )
                """;
            trimFiles.Parameters.AddWithValue("$limit", limit);
            trimFiles.ExecuteNonQuery();
        }
    }

    public void SaveLocalSnippet(SnippetRecord snippet, string scope)
    {
        lock (_gate)
        {
            var existing = FindSnippetUnlocked(snippet.Id);
            snippet.LocalRevision = (existing?.LocalRevision ?? 0) + 1;
            snippet.Dirty = true;
            snippet.DirtyScope = scope;
            UpsertSnippetUnlocked(snippet);
        }
    }

    public void SaveLocalBatch(IReadOnlyList<ClipRecord> clips, IReadOnlyList<SnippetRecord> snippets, string scope)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            foreach (var clip in clips)
            {
                var existing = FindClipUnlocked(clip.Id);
                clip.LocalRevision = (existing?.LocalRevision ?? 0) + 1;
                clip.Dirty = clip.Kind != "files";
                clip.DirtyScope = clip.Dirty ? scope : "";
                UpsertClipUnlocked(clip);
            }

            foreach (var snippet in snippets)
            {
                var existing = FindSnippetUnlocked(snippet.Id);
                snippet.LocalRevision = (existing?.LocalRevision ?? 0) + 1;
                snippet.Dirty = true;
                snippet.DirtyScope = scope;
                UpsertSnippetUnlocked(snippet);
            }

            transaction.Commit();
        }
    }

    public SnippetRecord? FindSnippet(string id)
    {
        lock (_gate)
        {
            return FindSnippetUnlocked(id);
        }
    }

    public IReadOnlyList<SnippetRecord> ListSnippets(bool includeDeleted = false)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = includeDeleted
                ? "SELECT * FROM snippets ORDER BY name"
                : "SELECT * FROM snippets WHERE deleted=0 ORDER BY name";
            using var reader = command.ExecuteReader();
            var snippets = new List<SnippetRecord>();
            while (reader.Read())
            {
                snippets.Add(ReadSnippet(reader));
            }

            return snippets;
        }
    }

    public IReadOnlyList<SnippetRecord> DirtySnippets(string scope)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                SELECT * FROM snippets
                WHERE dirty=1 AND (dirty_scope=$scope OR dirty_scope='')
                ORDER BY created_at
                """;
            command.Parameters.AddWithValue("$scope", scope);
            using var reader = command.ExecuteReader();
            var snippets = new List<SnippetRecord>();
            while (reader.Read())
            {
                snippets.Add(ReadSnippet(reader));
            }

            return snippets;
        }
    }

    public void DeleteSnippet(string id, long deletedAtMs, string scope)
    {
        lock (_gate)
        {
            var existing = FindSnippetUnlocked(id);
            if (existing is null)
            {
                return;
            }

            existing.ApplyTombstone(deletedAtMs);
            existing.LocalRevision++;
            existing.Dirty = true;
            existing.DirtyScope = scope;
            UpsertSnippetUnlocked(existing);
        }
    }

    public SyncAccountState GetSyncAccountState(string scope)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT bookmark, needs_inventory, last_inventory, inbox_ready, device_registered, marker_ready, inbox_xwing FROM sync_accounts WHERE scope=$scope";
            command.Parameters.AddWithValue("$scope", scope);
            using var reader = command.ExecuteReader();
            if (!reader.Read())
            {
                return new SyncAccountState(0, true, 0, false, false, false);
            }

            return new SyncAccountState(
                (ulong)reader.GetInt64(0),
                reader.GetInt64(1) != 0,
                reader.GetInt64(2),
                reader.GetInt64(3) != 0,
                reader.GetInt64(4) != 0,
                reader.GetInt64(5) != 0,
                reader.GetInt64(6) != 0);
        }
    }

    public void SaveSyncAccountState(string scope, SyncAccountState state)
    {
        lock (_gate)
        {
            SaveSyncAccountStateUnlocked(scope, state);
        }
    }

    public SyncRecordState? GetSyncRecordState(string scope, string collection, string id)
    {
        lock (_gate)
        {
            return GetSyncRecordStateUnlocked(scope, collection, id);
        }
    }

    public void SaveSyncRecordState(string scope, string collection, string id, SyncRecordState state)
    {
        lock (_gate)
        {
            SaveSyncRecordStateUnlocked(scope, collection, id, state);
        }
    }

    public void CommitClipUpload(
        string scope,
        string id,
        long uploadedRevision,
        ulong position,
        string envelopeDigest,
        string filesJson,
        IReadOnlyList<string> removedFileIds)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            SaveSyncRecordStateUnlocked(scope, ClipSync.Clips, id, new SyncRecordState(position, envelopeDigest, filesJson, "", ""));
            foreach (var fileId in removedFileIds)
            {
                AddFileRemovalUnlocked(scope, fileId);
            }

            var current = FindClipUnlocked(id);
            if (current is not null && current.LocalRevision == uploadedRevision)
            {
                current.Dirty = false;
                current.DirtyScope = "";
                UpsertClipUnlocked(current);
            }

            transaction.Commit();
        }
    }

    public ClipRecord CommitClipMerge(
        string scope,
        string id,
        Func<ClipRecord?, (ClipRecord Merged, bool KeepDirty)> merge,
        ulong position,
        string envelopeDigest,
        string filesJson,
        string stagedPendingJson,
        IReadOnlyList<string> uploadedDroppedFileIds,
        IReadOnlyList<string> agreedDroppedFileIds,
        IReadOnlyList<string> retainedFileIds)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            var current = FindClipUnlocked(id);
            var (merged, keepDirty) = merge(current);
            merged.LocalRevision = current?.LocalRevision ?? 0;
            merged.Dirty = keepDirty;
            merged.DirtyScope = keepDirty ? scope : "";
            UpsertClipUnlocked(merged);
            // Uploads that the newer record does not name are unreferenced. An agreed id is queued only
            // when the local edit wins, because that edit is about to write a record without it.
            foreach (var fileId in uploadedDroppedFileIds)
            {
                AddFileRemovalUnlocked(scope, fileId);
            }

            if (keepDirty)
            {
                foreach (var fileId in agreedDroppedFileIds)
                {
                    AddFileRemovalUnlocked(scope, fileId);
                }
            }

            foreach (var fileId in retainedFileIds)
            {
                RemoveFileRemovalUnlocked(scope, fileId);
            }

            var pendingJson = keepDirty ? stagedPendingJson : "";
            SaveSyncRecordStateUnlocked(scope, ClipSync.Clips, id, new SyncRecordState(position, envelopeDigest, filesJson, pendingJson, ""));
            transaction.Commit();
            return merged;
        }
    }

    public void CommitSnippetUpload(string scope, string collection, string id, long uploadedRevision, ulong position, string envelopeDigest)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            SaveSyncRecordStateUnlocked(scope, collection, id, new SyncRecordState(position, envelopeDigest, "{}", "", ""));
            var current = FindSnippetUnlocked(id);
            if (current is not null && current.LocalRevision == uploadedRevision)
            {
                current.Dirty = false;
                current.DirtyScope = "";
                UpsertSnippetUnlocked(current);
            }

            transaction.Commit();
        }
    }

    public SnippetRecord CommitSnippetMerge(
        string scope,
        string collection,
        string id,
        Func<SnippetRecord?, (SnippetRecord Merged, bool KeepDirty)> merge,
        ulong position,
        string envelopeDigest)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            var current = FindSnippetUnlocked(id);
            var (merged, keepDirty) = merge(current);
            merged.LocalRevision = current?.LocalRevision ?? 0;
            merged.Dirty = keepDirty;
            merged.DirtyScope = keepDirty ? scope : "";
            UpsertSnippetUnlocked(merged);
            SaveSyncRecordStateUnlocked(scope, collection, id, new SyncRecordState(position, envelopeDigest, "{}", "", ""));
            transaction.Commit();
            return merged;
        }
    }

    public IReadOnlyList<string> ListFileRemovals(string scope)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT file_id FROM sync_file_removals WHERE scope=$scope ORDER BY file_id";
            command.Parameters.AddWithValue("$scope", scope);
            using var reader = command.ExecuteReader();
            var ids = new List<string>();
            while (reader.Read())
            {
                ids.Add(reader.GetString(0));
            }

            return ids;
        }
    }

    public void AddFileRemoval(string scope, string fileId)
    {
        lock (_gate)
        {
            AddFileRemovalUnlocked(scope, fileId);
        }
    }

    public void RemoveFileRemoval(string scope, string fileId)
    {
        lock (_gate)
        {
            RemoveFileRemovalUnlocked(scope, fileId);
        }
    }

    public void ClearPendingForScope(string scope)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            using var clearClips = _connection.CreateCommand();
            clearClips.CommandText = "UPDATE clips SET dirty=0, dirty_scope='' WHERE dirty_scope=$scope OR dirty_scope=''";
            clearClips.Parameters.AddWithValue("$scope", scope);
            clearClips.ExecuteNonQuery();

            using var clearSnippets = _connection.CreateCommand();
            clearSnippets.CommandText = "UPDATE snippets SET dirty=0, dirty_scope='' WHERE dirty_scope=$scope OR dirty_scope=''";
            clearSnippets.Parameters.AddWithValue("$scope", scope);
            clearSnippets.ExecuteNonQuery();

            using var clearPending = _connection.CreateCommand();
            clearPending.CommandText = "UPDATE sync_records SET pending_json='' WHERE scope=$scope";
            clearPending.Parameters.AddWithValue("$scope", scope);
            clearPending.ExecuteNonQuery();

            transaction.Commit();
        }
    }

    public bool TryConsumePairing(string kind, string pairingIdHex, long expiresAt, long nowSeconds)
    {
        lock (_gate)
        {
            using var transaction = _connection.BeginTransaction();
            using var prune = _connection.CreateCommand();
            prune.CommandText = "DELETE FROM pairing_consumed WHERE expires_at <= $now";
            prune.Parameters.AddWithValue("$now", nowSeconds);
            prune.ExecuteNonQuery();

            if (nowSeconds >= expiresAt)
            {
                transaction.Commit();
                return false;
            }

            using var check = _connection.CreateCommand();
            check.CommandText = "SELECT COUNT(1) FROM pairing_consumed WHERE kind=$kind AND pairing_id=$id";
            check.Parameters.AddWithValue("$kind", kind);
            check.Parameters.AddWithValue("$id", pairingIdHex);
            var exists = Convert.ToInt64(check.ExecuteScalar(), CultureInfo.InvariantCulture) > 0;
            if (exists)
            {
                transaction.Commit();
                return false;
            }

            using var insert = _connection.CreateCommand();
            insert.CommandText = "INSERT INTO pairing_consumed (kind, pairing_id, expires_at) VALUES ($kind, $id, $expires)";
            insert.Parameters.AddWithValue("$kind", kind);
            insert.Parameters.AddWithValue("$id", pairingIdHex);
            insert.Parameters.AddWithValue("$expires", expiresAt);
            insert.ExecuteNonQuery();
            transaction.Commit();
            return true;
        }
    }

    public bool IsPairingConsumed(string kind, string pairingIdHex, long nowSeconds)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT COUNT(1) FROM pairing_consumed WHERE kind=$kind AND pairing_id=$id AND expires_at > $now";
            command.Parameters.AddWithValue("$kind", kind);
            command.Parameters.AddWithValue("$id", pairingIdHex);
            command.Parameters.AddWithValue("$now", nowSeconds);
            return Convert.ToInt64(command.ExecuteScalar(), CultureInfo.InvariantCulture) > 0;
        }
    }

    public bool? PhoneNoticeWasTyped(string accountId, string id, long now)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                SELECT typed FROM phone_notices_acted
                WHERE account_id=$account AND id=$id AND expires_at > $now
                """;
            command.Parameters.AddWithValue("$account", accountId);
            command.Parameters.AddWithValue("$id", id);
            command.Parameters.AddWithValue("$now", now);
            return command.ExecuteScalar() is long typed ? typed != 0 : null;
        }
    }

    public bool TryClaimPhoneNotice(string accountId, string id, long expires, long now)
    {
        lock (_gate)
        {
            PrunePhoneNotices(now);

            using var claim = _connection.CreateCommand();
            claim.CommandText = """
                INSERT INTO phone_notices_acted (account_id, id, expires_at, typed)
                SELECT $account, $id, $expires, 0 WHERE $expires > $now
                ON CONFLICT(account_id, id) DO NOTHING
                """;
            claim.Parameters.AddWithValue("$account", accountId);
            claim.Parameters.AddWithValue("$id", id);
            claim.Parameters.AddWithValue("$expires", expires);
            claim.Parameters.AddWithValue("$now", now);
            return claim.ExecuteNonQuery() == 1;
        }
    }

    public void MarkPhoneNoticeTyped(string accountId, string id)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "UPDATE phone_notices_acted SET typed=1 WHERE account_id=$account AND id=$id";
            command.Parameters.AddWithValue("$account", accountId);
            command.Parameters.AddWithValue("$id", id);
            command.ExecuteNonQuery();
        }
    }

    private void PrunePhoneNotices(long now)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = "DELETE FROM phone_notices_acted WHERE expires_at <= $now";
        command.Parameters.AddWithValue("$now", now);
        command.ExecuteNonQuery();
    }

    public void SaveDeviceRecord(string scope, string deviceIdHex, string recordJson)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                INSERT INTO sync_devices (scope, device_id, record_json) VALUES ($scope, $id, $json)
                ON CONFLICT(scope, device_id) DO UPDATE SET record_json=$json
                """;
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$id", deviceIdHex);
            command.Parameters.AddWithValue("$json", recordJson);
            command.ExecuteNonQuery();
        }
    }

    public IReadOnlyList<(string DeviceId, string RecordJson)> ListDeviceRecords(string scope)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT device_id, record_json FROM sync_devices WHERE scope=$scope ORDER BY device_id";
            command.Parameters.AddWithValue("$scope", scope);
            using var reader = command.ExecuteReader();
            var rows = new List<(string, string)>();
            while (reader.Read())
            {
                rows.Add((reader.GetString(0), reader.GetString(1)));
            }

            return rows;
        }
    }

    /// <summary>Stores the item of a record in a collection that keeps its items as JSON, such as notices.</summary>
    public void SaveJsonRecord(string scope, string collection, string id, string json, bool dirty)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                INSERT INTO sync_json_records (scope, collection, id, json, dirty) VALUES ($scope, $collection, $id, $json, $dirty)
                ON CONFLICT(scope, collection, id) DO UPDATE SET json=$json, dirty=$dirty
                """;
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$collection", collection);
            command.Parameters.AddWithValue("$id", id);
            command.Parameters.AddWithValue("$json", json);
            command.Parameters.AddWithValue("$dirty", dirty ? 1 : 0);
            command.ExecuteNonQuery();
        }
    }

    public JsonRecordRow? FindJsonRecord(string scope, string collection, string id)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT id, json, dirty FROM sync_json_records WHERE scope=$scope AND collection=$collection AND id=$id";
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$collection", collection);
            command.Parameters.AddWithValue("$id", id);
            using var reader = command.ExecuteReader();
            return reader.Read() ? new JsonRecordRow(reader.GetString(0), reader.GetString(1), reader.GetInt32(2) != 0) : null;
        }
    }

    public IReadOnlyList<JsonRecordRow> ListJsonRecords(string scope, string collection, bool dirtyOnly = false)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT id, json, dirty FROM sync_json_records WHERE scope=$scope AND collection=$collection"
                + (dirtyOnly ? " AND dirty=1" : "") + " ORDER BY id";
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$collection", collection);
            using var reader = command.ExecuteReader();
            var rows = new List<JsonRecordRow>();
            while (reader.Read())
            {
                rows.Add(new JsonRecordRow(reader.GetString(0), reader.GetString(1), reader.GetInt32(2) != 0));
            }

            return rows;
        }
    }

    /// <summary>Marks a record as uploaded, unless it changed since the copy that went up.</summary>
    public void MarkJsonRecordClean(string scope, string collection, string id, string uploadedJson)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "UPDATE sync_json_records SET dirty=0 WHERE scope=$scope AND collection=$collection AND id=$id AND json=$json";
            command.Parameters.AddWithValue("$scope", scope);
            command.Parameters.AddWithValue("$collection", collection);
            command.Parameters.AddWithValue("$id", id);
            command.Parameters.AddWithValue("$json", uploadedJson);
            command.ExecuteNonQuery();
        }
    }

    public string? GetSetting(string key)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT value FROM settings WHERE key=$key";
            command.Parameters.AddWithValue("$key", key);
            var value = command.ExecuteScalar();
            return value is string text ? text : null;
        }
    }

    public void SetSetting(string key, string value)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = """
                INSERT INTO settings (key, value) VALUES ($key, $value)
                ON CONFLICT(key) DO UPDATE SET value=$value
                """;
            command.Parameters.AddWithValue("$key", key);
            command.Parameters.AddWithValue("$value", value);
            command.ExecuteNonQuery();
        }
    }

    public UsageRecord NoteUse(string key, long now)
    {
        lock (_gate)
        {
            var current = GetUsage(key);
            var next = new UsageRecord { Key = key, Weight = (current?.Weight ?? 0) + 1, LastUsed = now };
            using var command = _connection.CreateCommand();
            command.CommandText = """
                INSERT INTO usage (key, weight, last_used) VALUES ($key, $weight, $last)
                ON CONFLICT(key) DO UPDATE SET weight=$weight, last_used=$last
                """;
            command.Parameters.AddWithValue("$key", key);
            command.Parameters.AddWithValue("$weight", next.Weight);
            command.Parameters.AddWithValue("$last", next.LastUsed);
            command.ExecuteNonQuery();
            return next;
        }
    }

    public UsageRecord? GetUsage(string key)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT key, weight, last_used FROM usage WHERE key=$key";
            command.Parameters.AddWithValue("$key", key);
            using var reader = command.ExecuteReader();
            if (!reader.Read())
            {
                return null;
            }

            return new UsageRecord { Key = reader.GetString(0), Weight = reader.GetDouble(1), LastUsed = reader.GetInt64(2) };
        }
    }

    public IReadOnlyList<UsageRecord> AllUsage()
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT key, weight, last_used FROM usage";
            using var reader = command.ExecuteReader();
            var rows = new List<UsageRecord>();
            while (reader.Read())
            {
                rows.Add(new UsageRecord { Key = reader.GetString(0), Weight = reader.GetDouble(1), LastUsed = reader.GetInt64(2) });
            }

            return rows;
        }
    }

    public void AddExcludedApp(string name)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "INSERT INTO excluded_apps (name) VALUES ($name) ON CONFLICT(name) DO NOTHING";
            command.Parameters.AddWithValue("$name", name);
            command.ExecuteNonQuery();
        }
    }

    public void RemoveExcludedApp(string name)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "DELETE FROM excluded_apps WHERE name=$name";
            command.Parameters.AddWithValue("$name", name);
            command.ExecuteNonQuery();
        }
    }

    public IReadOnlyList<string> ExcludedApps()
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT name FROM excluded_apps ORDER BY name";
            using var reader = command.ExecuteReader();
            var names = new List<string>();
            while (reader.Read())
            {
                names.Add(reader.GetString(0));
            }

            return names;
        }
    }

    public void DeleteSetting(string key)
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "DELETE FROM settings WHERE key=$key";
            command.Parameters.AddWithValue("$key", key);
            command.ExecuteNonQuery();
        }
    }

    public IReadOnlyList<(string Key, string Value)> ListSettings()
    {
        lock (_gate)
        {
            using var command = _connection.CreateCommand();
            command.CommandText = "SELECT key, value FROM settings ORDER BY key";
            using var reader = command.ExecuteReader();
            var rows = new List<(string Key, string Value)>();
            while (reader.Read())
            {
                rows.Add((reader.GetString(0), reader.GetString(1)));
            }

            return rows;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            _connection.Dispose();
        }
    }

    private void Create()
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            CREATE TABLE IF NOT EXISTS clips (
              id TEXT PRIMARY KEY,
              kind TEXT NOT NULL,
              title TEXT NOT NULL,
              body TEXT NOT NULL,
              source_app TEXT NOT NULL,
              created INTEGER NOT NULL,
              changed INTEGER NOT NULL,
              pinned INTEGER NOT NULL,
              pinned_at INTEGER NOT NULL DEFAULT 0,
              bookmarked INTEGER NOT NULL DEFAULT 0,
              bookmarked_at INTEGER NOT NULL DEFAULT 0,
              tags_json TEXT NOT NULL DEFAULT '[]',
              tags_at INTEGER NOT NULL DEFAULT 0,
              deleted INTEGER NOT NULL,
              deleted_at INTEGER NOT NULL,
              file_path TEXT NOT NULL,
              image BLOB,
              text_blob BLOB,
              has_rich_content INTEGER NOT NULL DEFAULT 0,
              ocr_text TEXT,
              is_truncated INTEGER NOT NULL DEFAULT 0,
              original_size_bytes INTEGER,
              search_index TEXT,
              ai_tags_json TEXT NOT NULL DEFAULT '[]',
              ai_title TEXT,
              ai_enriched_at INTEGER,
              device_origin TEXT NOT NULL DEFAULT '',
              device_name TEXT NOT NULL DEFAULT '',
              source_json TEXT,
              extras_json TEXT,
              from_inbox INTEGER NOT NULL,
              inbox_source TEXT NOT NULL,
              local_revision INTEGER NOT NULL DEFAULT 0,
              dirty INTEGER NOT NULL,
              dirty_scope TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS snippets (
              id TEXT PRIMARY KEY,
              created_at INTEGER NOT NULL DEFAULT 0,
              name TEXT NOT NULL,
              name_changed_at INTEGER NOT NULL DEFAULT 0,
              body TEXT NOT NULL,
              text_changed_at INTEGER NOT NULL DEFAULT 0,
              keyword TEXT NOT NULL,
              keyword_changed_at INTEGER NOT NULL DEFAULT 0,
              kind INTEGER NOT NULL DEFAULT 0,
              group_name TEXT NOT NULL DEFAULT '',
              group_changed_at INTEGER NOT NULL DEFAULT 0,
              deleted INTEGER NOT NULL DEFAULT 0,
              deleted_changed_at INTEGER NOT NULL DEFAULT 0,
              extras_json TEXT,
              local_revision INTEGER NOT NULL DEFAULT 0,
              dirty INTEGER NOT NULL DEFAULT 0,
              dirty_scope TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS sync_accounts (
              scope TEXT PRIMARY KEY,
              bookmark INTEGER NOT NULL DEFAULT 0,
              needs_inventory INTEGER NOT NULL DEFAULT 1,
              last_inventory INTEGER NOT NULL DEFAULT 0,
              inbox_ready INTEGER NOT NULL DEFAULT 0,
              device_registered INTEGER NOT NULL DEFAULT 0,
              marker_ready INTEGER NOT NULL DEFAULT 0,
              inbox_xwing INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS sync_records (
              scope TEXT NOT NULL,
              collection TEXT NOT NULL,
              id TEXT NOT NULL,
              remote_position INTEGER NOT NULL DEFAULT 0,
              envelope_digest TEXT NOT NULL DEFAULT '',
              files_json TEXT NOT NULL DEFAULT '{}',
              pending_json TEXT NOT NULL DEFAULT '',
              rejected_digest TEXT NOT NULL DEFAULT '',
              PRIMARY KEY (scope, collection, id)
            );
            CREATE TABLE IF NOT EXISTS sync_file_removals (
              scope TEXT NOT NULL,
              file_id TEXT NOT NULL,
              PRIMARY KEY (scope, file_id)
            );
            CREATE TABLE IF NOT EXISTS pairing_consumed (
              kind TEXT NOT NULL,
              pairing_id TEXT NOT NULL,
              expires_at INTEGER NOT NULL,
              PRIMARY KEY (kind, pairing_id)
            );
            CREATE TABLE IF NOT EXISTS phone_notices_acted (
              account_id TEXT NOT NULL,
              id TEXT NOT NULL,
              expires_at INTEGER NOT NULL,
              typed INTEGER NOT NULL,
              PRIMARY KEY (account_id, id)
            );
            CREATE TABLE IF NOT EXISTS sync_devices (
              scope TEXT NOT NULL,
              device_id TEXT NOT NULL,
              record_json TEXT NOT NULL,
              PRIMARY KEY (scope, device_id)
            );
            CREATE TABLE IF NOT EXISTS sync_json_records (
              scope TEXT NOT NULL,
              collection TEXT NOT NULL,
              id TEXT NOT NULL,
              json TEXT NOT NULL,
              dirty INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY (scope, collection, id)
            );
            CREATE TABLE IF NOT EXISTS settings (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS usage (
              key TEXT PRIMARY KEY,
              weight REAL NOT NULL,
              last_used INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS excluded_apps (
              name TEXT PRIMARY KEY
            );
            """;
        command.ExecuteNonQuery();
        EnsureColumns("clips", [
            ("pinned_at", "INTEGER NOT NULL DEFAULT 0"),
            ("bookmarked", "INTEGER NOT NULL DEFAULT 0"),
            ("bookmarked_at", "INTEGER NOT NULL DEFAULT 0"),
            ("tags_json", "TEXT NOT NULL DEFAULT '[]'"),
            ("tags_at", "INTEGER NOT NULL DEFAULT 0"),
            ("text_blob", "BLOB"),
            ("has_rich_content", "INTEGER NOT NULL DEFAULT 0"),
            ("ocr_text", "TEXT"),
            ("is_truncated", "INTEGER NOT NULL DEFAULT 0"),
            ("original_size_bytes", "INTEGER"),
            ("search_index", "TEXT"),
            ("ai_tags_json", "TEXT NOT NULL DEFAULT '[]'"),
            ("ai_title", "TEXT"),
            ("ai_enriched_at", "INTEGER"),
            ("device_origin", "TEXT NOT NULL DEFAULT ''"),
            ("device_name", "TEXT NOT NULL DEFAULT ''"),
            ("source_json", "TEXT"),
            ("extras_json", "TEXT"),
            ("local_revision", "INTEGER NOT NULL DEFAULT 0"),
            ("dirty_scope", "TEXT NOT NULL DEFAULT ''"),
        ]);
        EnsureColumns("sync_accounts", [
            ("marker_ready", "INTEGER NOT NULL DEFAULT 0"),
            ("inbox_xwing", "INTEGER NOT NULL DEFAULT 0"),
        ]);
        EnsureColumns("snippets", [
            ("created_at", "INTEGER NOT NULL DEFAULT 0"),
            ("name_changed_at", "INTEGER NOT NULL DEFAULT 0"),
            ("text_changed_at", "INTEGER NOT NULL DEFAULT 0"),
            ("keyword_changed_at", "INTEGER NOT NULL DEFAULT 0"),
            ("kind", "INTEGER NOT NULL DEFAULT 0"),
            ("group_name", "TEXT NOT NULL DEFAULT ''"),
            ("group_changed_at", "INTEGER NOT NULL DEFAULT 0"),
            ("deleted", "INTEGER NOT NULL DEFAULT 0"),
            ("deleted_changed_at", "INTEGER NOT NULL DEFAULT 0"),
            ("extras_json", "TEXT"),
            ("local_revision", "INTEGER NOT NULL DEFAULT 0"),
            ("dirty", "INTEGER NOT NULL DEFAULT 0"),
            ("dirty_scope", "TEXT NOT NULL DEFAULT ''"),
        ]);
        using var index = _connection.CreateCommand();
        index.CommandText = "CREATE INDEX IF NOT EXISTS clips_live ON clips(pinned DESC, changed DESC, created DESC) WHERE deleted=0";
        index.ExecuteNonQuery();
    }

    private void EnsureColumns(string table, (string Name, string Definition)[] columns)
    {
        var existing = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        using (var info = _connection.CreateCommand())
        {
            info.CommandText = "PRAGMA table_info(" + table + ")";
            using var reader = info.ExecuteReader();
            while (reader.Read())
            {
                existing.Add(reader.GetString(1));
            }
        }

        foreach (var (name, definition) in columns)
        {
            if (existing.Contains(name))
            {
                continue;
            }

            using var alter = _connection.CreateCommand();
            alter.CommandText = "ALTER TABLE " + table + " ADD COLUMN " + name + " " + definition;
            alter.ExecuteNonQuery();
        }
    }

    private ClipRecord? FindClipUnlocked(string id)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = "SELECT * FROM clips WHERE id=$id";
        command.Parameters.AddWithValue("$id", id);
        using var reader = command.ExecuteReader();
        return reader.Read() ? ReadClip(reader) : null;
    }

    private void UpsertClipUnlocked(ClipRecord clip)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            INSERT INTO clips (
              id, kind, title, body, source_app, created, changed,
              pinned, pinned_at, bookmarked, bookmarked_at, tags_json, tags_at,
              deleted, deleted_at, file_path, image, text_blob,
              has_rich_content, ocr_text, is_truncated, original_size_bytes, search_index,
              ai_tags_json, ai_title, ai_enriched_at, device_origin, device_name, source_json, extras_json,
              from_inbox, inbox_source, local_revision, dirty, dirty_scope
            )
            VALUES (
              $id, $kind, $title, $body, $source, $created, $changed,
              $pinned, $pinnedAt, $bookmarked, $bookmarkedAt, $tagsJson, $tagsAt,
              $deleted, $deletedAt, $path, $image, $textBlob,
              $hasRich, $ocrText, $isTruncated, $originalSize, $searchIndex,
              $aiTagsJson, $aiTitle, $aiEnrichedAt, $deviceOrigin, $deviceName, $sourceJson, $extrasJson,
              $inbox, $inboxSource, $localRevision, $dirty, $dirtyScope
            )
            ON CONFLICT(id) DO UPDATE SET
              kind=$kind, title=$title, body=$body, source_app=$source, created=$created, changed=$changed,
              pinned=$pinned, pinned_at=$pinnedAt, bookmarked=$bookmarked, bookmarked_at=$bookmarkedAt,
              tags_json=$tagsJson, tags_at=$tagsAt, deleted=$deleted, deleted_at=$deletedAt,
              file_path=$path, image=$image, text_blob=$textBlob, has_rich_content=$hasRich,
              ocr_text=$ocrText, is_truncated=$isTruncated, original_size_bytes=$originalSize,
              search_index=$searchIndex, ai_tags_json=$aiTagsJson, ai_title=$aiTitle,
              ai_enriched_at=$aiEnrichedAt, device_origin=$deviceOrigin, device_name=$deviceName, source_json=$sourceJson,
              extras_json=$extrasJson, from_inbox=$inbox, inbox_source=$inboxSource,
              local_revision=$localRevision, dirty=$dirty, dirty_scope=$dirtyScope
            """;
        BindClip(command, clip);
        command.ExecuteNonQuery();
    }

    private SnippetRecord? FindSnippetUnlocked(string id)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = "SELECT * FROM snippets WHERE id=$id";
        command.Parameters.AddWithValue("$id", id);
        using var reader = command.ExecuteReader();
        return reader.Read() ? ReadSnippet(reader) : null;
    }

    private void UpsertSnippetUnlocked(SnippetRecord snippet)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            INSERT INTO snippets (
              id, kind, created_at, name, name_changed_at, body, text_changed_at,
              keyword, keyword_changed_at, group_name, group_changed_at, deleted, deleted_changed_at,
              extras_json, local_revision, dirty, dirty_scope
            )
            VALUES (
              $id, $kind, $createdAt, $name, $nameChangedAt, $body, $textChangedAt,
              $keyword, $keywordChangedAt, $group, $groupChangedAt, $deleted, $deletedChangedAt,
              $extrasJson, $localRevision, $dirty, $dirtyScope
            )
            ON CONFLICT(id) DO UPDATE SET
              kind=$kind, created_at=$createdAt, name=$name, name_changed_at=$nameChangedAt,
              body=$body, text_changed_at=$textChangedAt,
              keyword=$keyword, keyword_changed_at=$keywordChangedAt,
              group_name=$group, group_changed_at=$groupChangedAt,
              deleted=$deleted, deleted_changed_at=$deletedChangedAt,
              extras_json=$extrasJson, local_revision=$localRevision,
              dirty=$dirty, dirty_scope=$dirtyScope
            """;
        command.Parameters.AddWithValue("$id", snippet.Id);
        command.Parameters.AddWithValue("$createdAt", snippet.CreatedAt);
        command.Parameters.AddWithValue("$name", snippet.Name);
        command.Parameters.AddWithValue("$nameChangedAt", snippet.NameChangedAt);
        command.Parameters.AddWithValue("$body", snippet.Body);
        command.Parameters.AddWithValue("$textChangedAt", snippet.TextChangedAt);
        command.Parameters.AddWithValue("$keyword", snippet.Keyword);
        command.Parameters.AddWithValue("$keywordChangedAt", snippet.KeywordChangedAt);
        command.Parameters.AddWithValue("$kind", (int)snippet.Kind);
        command.Parameters.AddWithValue("$group", snippet.Group);
        command.Parameters.AddWithValue("$groupChangedAt", snippet.GroupChangedAt);
        command.Parameters.AddWithValue("$deleted", snippet.Deleted ? 1 : 0);
        command.Parameters.AddWithValue("$deletedChangedAt", snippet.DeletedChangedAt);
        command.Parameters.AddWithValue("$extrasJson", snippet.ExtrasJson ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$localRevision", snippet.LocalRevision);
        command.Parameters.AddWithValue("$dirty", snippet.Dirty ? 1 : 0);
        command.Parameters.AddWithValue("$dirtyScope", snippet.DirtyScope);
        command.ExecuteNonQuery();
    }

    private void SaveSyncAccountStateUnlocked(string scope, SyncAccountState state)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            INSERT INTO sync_accounts (scope, bookmark, needs_inventory, last_inventory, inbox_ready, device_registered, marker_ready, inbox_xwing)
            VALUES ($scope, $bookmark, $needsInventory, $lastInventory, $inboxReady, $deviceRegistered, $markerReady, $inboxXWing)
            ON CONFLICT(scope) DO UPDATE SET
              bookmark=$bookmark, needs_inventory=$needsInventory, last_inventory=$lastInventory,
              inbox_ready=$inboxReady, device_registered=$deviceRegistered, marker_ready=$markerReady,
              inbox_xwing=$inboxXWing
            """;
        command.Parameters.AddWithValue("$scope", scope);
        command.Parameters.AddWithValue("$bookmark", (long)state.Bookmark);
        command.Parameters.AddWithValue("$needsInventory", state.NeedsInventory ? 1 : 0);
        command.Parameters.AddWithValue("$lastInventory", state.LastInventory);
        command.Parameters.AddWithValue("$inboxReady", state.InboxReady ? 1 : 0);
        command.Parameters.AddWithValue("$deviceRegistered", state.DeviceRegistered ? 1 : 0);
        command.Parameters.AddWithValue("$markerReady", state.MarkerReady ? 1 : 0);
        command.Parameters.AddWithValue("$inboxXWing", state.InboxXWingSettled ? 1 : 0);
        command.ExecuteNonQuery();
    }

    private SyncRecordState? GetSyncRecordStateUnlocked(string scope, string collection, string id)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            SELECT remote_position, envelope_digest, files_json, pending_json, rejected_digest
            FROM sync_records
            WHERE scope=$scope AND collection=$collection AND id=$id
            """;
        command.Parameters.AddWithValue("$scope", scope);
        command.Parameters.AddWithValue("$collection", collection);
        command.Parameters.AddWithValue("$id", id);
        using var reader = command.ExecuteReader();
        if (!reader.Read())
        {
            return null;
        }

        return new SyncRecordState(
            (ulong)reader.GetInt64(0),
            reader.GetString(1),
            reader.GetString(2),
            reader.GetString(3),
            reader.GetString(4));
    }

    private void SaveSyncRecordStateUnlocked(string scope, string collection, string id, SyncRecordState state)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = """
            INSERT INTO sync_records (scope, collection, id, remote_position, envelope_digest, files_json, pending_json, rejected_digest)
            VALUES ($scope, $collection, $id, $position, $digest, $filesJson, $pendingJson, $rejectedDigest)
            ON CONFLICT(scope, collection, id) DO UPDATE SET
              remote_position=$position, envelope_digest=$digest, files_json=$filesJson,
              pending_json=$pendingJson, rejected_digest=$rejectedDigest
            """;
        command.Parameters.AddWithValue("$scope", scope);
        command.Parameters.AddWithValue("$collection", collection);
        command.Parameters.AddWithValue("$id", id);
        command.Parameters.AddWithValue("$position", (long)state.RemotePosition);
        command.Parameters.AddWithValue("$digest", state.EnvelopeDigest);
        command.Parameters.AddWithValue("$filesJson", state.FilesJson);
        command.Parameters.AddWithValue("$pendingJson", state.PendingJson);
        command.Parameters.AddWithValue("$rejectedDigest", state.RejectedDigest);
        command.ExecuteNonQuery();
    }

    private void AddFileRemovalUnlocked(string scope, string fileId)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = "INSERT INTO sync_file_removals (scope, file_id) VALUES ($scope, $fileId) ON CONFLICT(scope, file_id) DO NOTHING";
        command.Parameters.AddWithValue("$scope", scope);
        command.Parameters.AddWithValue("$fileId", fileId);
        command.ExecuteNonQuery();
    }

    private void RemoveFileRemovalUnlocked(string scope, string fileId)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = "DELETE FROM sync_file_removals WHERE scope=$scope AND file_id=$fileId";
        command.Parameters.AddWithValue("$scope", scope);
        command.Parameters.AddWithValue("$fileId", fileId);
        command.ExecuteNonQuery();
    }

    private static void BindClip(SqliteCommand command, ClipRecord clip)
    {
        command.Parameters.AddWithValue("$id", clip.Id);
        command.Parameters.AddWithValue("$kind", clip.Kind);
        command.Parameters.AddWithValue("$title", clip.Title);
        command.Parameters.AddWithValue("$body", clip.Body);
        command.Parameters.AddWithValue("$source", clip.SourceApp);
        command.Parameters.AddWithValue("$created", clip.Created);
        command.Parameters.AddWithValue("$changed", clip.Changed);
        command.Parameters.AddWithValue("$pinned", clip.Pinned ? 1 : 0);
        command.Parameters.AddWithValue("$pinnedAt", clip.PinnedAt);
        command.Parameters.AddWithValue("$bookmarked", clip.Bookmarked ? 1 : 0);
        command.Parameters.AddWithValue("$bookmarkedAt", clip.BookmarkedAt);
        command.Parameters.AddWithValue("$tagsJson", clip.TagsJson);
        command.Parameters.AddWithValue("$tagsAt", clip.TagsAt);
        command.Parameters.AddWithValue("$deleted", clip.Deleted ? 1 : 0);
        command.Parameters.AddWithValue("$deletedAt", clip.DeletedAt);
        command.Parameters.AddWithValue("$path", clip.FilePath);
        command.Parameters.AddWithValue("$image", clip.Image ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$textBlob", clip.TextBlob ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$hasRich", clip.HasRichContent ? 1 : 0);
        command.Parameters.AddWithValue("$ocrText", clip.OcrText ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$isTruncated", clip.IsTruncated ? 1 : 0);
        command.Parameters.AddWithValue("$originalSize", clip.OriginalSizeBytes ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$searchIndex", clip.SearchIndex ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$aiTagsJson", clip.AiTagsJson);
        command.Parameters.AddWithValue("$aiTitle", clip.AiTitle ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$aiEnrichedAt", clip.AiEnrichedAt ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$deviceOrigin", clip.DeviceOrigin);
        command.Parameters.AddWithValue("$deviceName", clip.DeviceName);
        command.Parameters.AddWithValue("$sourceJson", clip.SourceJson ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$extrasJson", clip.ExtrasJson ?? (object)DBNull.Value);
        command.Parameters.AddWithValue("$inbox", clip.FromInbox ? 1 : 0);
        command.Parameters.AddWithValue("$inboxSource", clip.InboxSource);
        command.Parameters.AddWithValue("$localRevision", clip.LocalRevision);
        command.Parameters.AddWithValue("$dirty", clip.Dirty ? 1 : 0);
        command.Parameters.AddWithValue("$dirtyScope", clip.DirtyScope);
    }

    private static ClipRecord ReadClip(SqliteDataReader reader) => new()
    {
        Id = reader.GetString(reader.GetOrdinal("id")),
        Kind = reader.GetString(reader.GetOrdinal("kind")),
        Title = reader.GetString(reader.GetOrdinal("title")),
        Body = reader.GetString(reader.GetOrdinal("body")),
        SourceApp = reader.GetString(reader.GetOrdinal("source_app")),
        Created = reader.GetInt64(reader.GetOrdinal("created")),
        Changed = reader.GetInt64(reader.GetOrdinal("changed")),
        Pinned = reader.GetInt64(reader.GetOrdinal("pinned")) != 0,
        PinnedAt = reader.GetInt64(reader.GetOrdinal("pinned_at")),
        Bookmarked = reader.GetInt64(reader.GetOrdinal("bookmarked")) != 0,
        BookmarkedAt = reader.GetInt64(reader.GetOrdinal("bookmarked_at")),
        TagsJson = reader.GetString(reader.GetOrdinal("tags_json")),
        TagsAt = reader.GetInt64(reader.GetOrdinal("tags_at")),
        Deleted = reader.GetInt64(reader.GetOrdinal("deleted")) != 0,
        DeletedAt = reader.GetInt64(reader.GetOrdinal("deleted_at")),
        FilePath = reader.GetString(reader.GetOrdinal("file_path")),
        Image = ReadBlob(reader, "image"),
        TextBlob = ReadBlob(reader, "text_blob"),
        HasRichContent = reader.GetInt64(reader.GetOrdinal("has_rich_content")) != 0,
        OcrText = ReadNullableString(reader, "ocr_text"),
        IsTruncated = reader.GetInt64(reader.GetOrdinal("is_truncated")) != 0,
        OriginalSizeBytes = ReadNullableInt(reader, "original_size_bytes"),
        SearchIndex = ReadNullableString(reader, "search_index"),
        AiTagsJson = reader.GetString(reader.GetOrdinal("ai_tags_json")),
        AiTitle = ReadNullableString(reader, "ai_title"),
        AiEnrichedAt = ReadNullableLong(reader, "ai_enriched_at"),
        DeviceOrigin = reader.GetString(reader.GetOrdinal("device_origin")),
        DeviceName = reader.GetString(reader.GetOrdinal("device_name")),
        SourceJson = ReadNullableString(reader, "source_json"),
        ExtrasJson = ReadNullableString(reader, "extras_json"),
        FromInbox = reader.GetInt64(reader.GetOrdinal("from_inbox")) != 0,
        InboxSource = reader.GetString(reader.GetOrdinal("inbox_source")),
        LocalRevision = reader.GetInt64(reader.GetOrdinal("local_revision")),
        Dirty = reader.GetInt64(reader.GetOrdinal("dirty")) != 0,
        DirtyScope = reader.GetString(reader.GetOrdinal("dirty_scope")),
    };

    private static SnippetRecord ReadSnippet(SqliteDataReader reader) => new()
    {
        Id = reader.GetString(reader.GetOrdinal("id")),
        Kind = (SavedKind)reader.GetInt64(reader.GetOrdinal("kind")),
        CreatedAt = reader.GetInt64(reader.GetOrdinal("created_at")),
        Name = reader.GetString(reader.GetOrdinal("name")),
        NameChangedAt = reader.GetInt64(reader.GetOrdinal("name_changed_at")),
        Body = reader.GetString(reader.GetOrdinal("body")),
        TextChangedAt = reader.GetInt64(reader.GetOrdinal("text_changed_at")),
        Keyword = reader.GetString(reader.GetOrdinal("keyword")),
        KeywordChangedAt = reader.GetInt64(reader.GetOrdinal("keyword_changed_at")),
        Group = reader.GetString(reader.GetOrdinal("group_name")),
        GroupChangedAt = reader.GetInt64(reader.GetOrdinal("group_changed_at")),
        Deleted = reader.GetInt64(reader.GetOrdinal("deleted")) != 0,
        DeletedChangedAt = reader.GetInt64(reader.GetOrdinal("deleted_changed_at")),
        ExtrasJson = ReadNullableString(reader, "extras_json"),
        LocalRevision = reader.GetInt64(reader.GetOrdinal("local_revision")),
        Dirty = reader.GetInt64(reader.GetOrdinal("dirty")) != 0,
        DirtyScope = reader.GetString(reader.GetOrdinal("dirty_scope")),
    };

    private static byte[]? ReadBlob(SqliteDataReader reader, string column)
    {
        var ordinal = reader.GetOrdinal(column);
        if (reader.IsDBNull(ordinal))
        {
            return null;
        }

        if (reader.GetValue(ordinal) is byte[] bytes)
        {
            return bytes;
        }

        throw new InvalidOperationException("A clip blob was stored in an unexpected form.");
    }

    private static string? ReadNullableString(SqliteDataReader reader, string column)
    {
        var ordinal = reader.GetOrdinal(column);
        return reader.IsDBNull(ordinal) ? null : reader.GetString(ordinal);
    }

    private static int? ReadNullableInt(SqliteDataReader reader, string column)
    {
        var ordinal = reader.GetOrdinal(column);
        return reader.IsDBNull(ordinal) ? null : reader.GetInt32(ordinal);
    }

    private static long? ReadNullableLong(SqliteDataReader reader, string column)
    {
        var ordinal = reader.GetOrdinal(column);
        return reader.IsDBNull(ordinal) ? null : reader.GetInt64(ordinal);
    }
}
