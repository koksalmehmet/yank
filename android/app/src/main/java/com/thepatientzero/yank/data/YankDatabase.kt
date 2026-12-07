// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase
import kotlinx.coroutines.flow.Flow

@Dao
interface ClipDao {
    @Query(
        """
        SELECT * FROM clips
        WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL
        ORDER BY isPinned DESC, timestampMs DESC
        """,
    )
    fun observeLiveClips(): Flow<List<ClipEntity>>

    @Query("SELECT * FROM clips WHERE id = :id LIMIT 1")
    suspend fun getById(id: String): ClipEntity?

    @Query("SELECT * FROM clips WHERE dirty = 1 AND syncAccountId = :accountId AND (deletedAtMs IS NOT NULL OR pendingDeleteAtMs IS NULL)")
    suspend fun getDirtyClipsForAccount(accountId: String): List<ClipEntity>

    @Query("SELECT * FROM clips WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL ORDER BY timestampMs DESC LIMIT 1")
    suspend fun getLatestLiveClip(): ClipEntity?

    @Query("SELECT * FROM clips WHERE deletedAtMs IS NULL")
    suspend fun getAllNonDeletedClips(): List<ClipEntity>

    @Query("SELECT * FROM clips WHERE pendingDeleteAtMs IS NOT NULL AND deletedAtMs IS NULL")
    suspend fun getPendingDeletes(): List<ClipEntity>

    @Query(
        """
        SELECT * FROM clips
        WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL
          AND (syncAccountId IS NULL OR syncAccountId != :accountId)
        """,
    )
    suspend fun getLiveClipsOutsideAccount(accountId: String): List<ClipEntity>

    @Query(
        """
        SELECT * FROM clips
        WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL AND syncAccountId = :accountId
        """,
    )
    suspend fun getLiveClipsForAccount(accountId: String): List<ClipEntity>

    @Query("SELECT COUNT(*) FROM clips WHERE imageFilename = :filename AND id != :excludeId")
    suspend fun countImageFilenameReferences(filename: String, excludeId: String): Int

    @Query("SELECT COUNT(*) FROM clips WHERE textFilename = :filename AND id != :excludeId")
    suspend fun countTextFilenameReferences(filename: String, excludeId: String): Int

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(clip: ClipEntity)

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertAll(clips: List<ClipEntity>)

    @Query("DELETE FROM clips WHERE id = :id")
    suspend fun deleteById(id: String)

    @Query(
        """
        UPDATE clips
        SET syncPosition = 0,
            dirty = 0,
            fileDescriptorJson = NULL,
            remoteClipJson = NULL,
            rejectedRevision = NULL,
            rejectedMaxRecordBytes = 0,
            rejectedMaxFileBytes = 0
        WHERE syncAccountId = :accountId AND deletedAtMs IS NULL
        """,
    )
    suspend fun clearSyncMetadataForLiveAccountClips(accountId: String)

    @Query("DELETE FROM clips WHERE syncAccountId = :accountId AND deletedAtMs IS NOT NULL")
    suspend fun deleteTombstonesForAccount(accountId: String)

    @Query("SELECT * FROM clips WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL AND isPinned = 0 AND isBookmarked = 0 AND timestampMs < :cutoffMs")
    suspend fun getClipsOlderThan(cutoffMs: Long): List<ClipEntity>

    @Query(
        """
        SELECT * FROM clips
        WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL AND isPinned = 0 AND isBookmarked = 0
        ORDER BY timestampMs DESC
        """,
    )
    suspend fun getUnprotectedLiveClipsNewestFirst(): List<ClipEntity>

    @Query(
        """
        SELECT * FROM clips
        WHERE deletedAtMs IS NULL AND pendingDeleteAtMs IS NULL AND (isPinned = 1 OR isBookmarked = 1)
        """,
    )
    suspend fun getProtectedLiveClips(): List<ClipEntity>
}

@Dao
interface SnippetDao {
    @Query("SELECT * FROM snippets WHERE syncAccountId = :accountId AND deleted = 0 ORDER BY name COLLATE NOCASE ASC")
    fun observeLiveSnippets(accountId: String): Flow<List<SnippetEntity>>

    @Query("SELECT * FROM snippets WHERE deleted = 0 ORDER BY name COLLATE NOCASE ASC")
    fun observeAllLiveSnippets(): Flow<List<SnippetEntity>>

    @Query("SELECT * FROM snippets WHERE id = :id LIMIT 1")
    suspend fun getById(id: String): SnippetEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(snippet: SnippetEntity)

    @Query("SELECT COUNT(*) FROM snippets WHERE deleted = 0 AND keyword = :keyword COLLATE NOCASE")
    suspend fun countLiveWithKeyword(keyword: String): Int

    @Query("SELECT * FROM snippets WHERE syncAccountId = :accountId AND dirty = 1")
    suspend fun getDirtyForAccount(accountId: String): List<SnippetEntity>

    /** Gives the items made without an account to [accountId], to be uploaded. */
    @Query("UPDATE snippets SET syncAccountId = :accountId, syncPosition = 0, dirty = 1 WHERE syncAccountId = ''")
    suspend fun adoptLocal(accountId: String)

    /** Keeps the items of an account that never reached the server on this phone, as items of no account. */
    @Query("UPDATE snippets SET syncAccountId = '', syncPosition = 0 WHERE syncAccountId = :accountId AND dirty = 1 AND deleted = 0")
    suspend fun detachUnsyncedFromAccount(accountId: String)

    @Query("DELETE FROM snippets WHERE syncAccountId = :accountId")
    suspend fun deleteForAccount(accountId: String)
}

@Dao
interface QuicklinkDao {
    @Query("SELECT * FROM quicklinks WHERE deleted = 0 ORDER BY name COLLATE NOCASE ASC")
    fun observeAllLiveQuicklinks(): Flow<List<QuicklinkEntity>>

    @Query("SELECT * FROM quicklinks WHERE id = :id LIMIT 1")
    suspend fun getById(id: String): QuicklinkEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(quicklink: QuicklinkEntity)

    @Query("SELECT COUNT(*) FROM quicklinks WHERE deleted = 0 AND keyword = :keyword COLLATE NOCASE")
    suspend fun countLiveWithKeyword(keyword: String): Int

    @Query("SELECT * FROM quicklinks WHERE syncAccountId = :accountId AND dirty = 1")
    suspend fun getDirtyForAccount(accountId: String): List<QuicklinkEntity>

    /** Gives the items made without an account to [accountId], to be uploaded. */
    @Query("UPDATE quicklinks SET syncAccountId = :accountId, syncPosition = 0, dirty = 1 WHERE syncAccountId = ''")
    suspend fun adoptLocal(accountId: String)

    /** Keeps the items of an account that never reached the server on this phone, as items of no account. */
    @Query("UPDATE quicklinks SET syncAccountId = '', syncPosition = 0 WHERE syncAccountId = :accountId AND dirty = 1 AND deleted = 0")
    suspend fun detachUnsyncedFromAccount(accountId: String)

    @Query("DELETE FROM quicklinks WHERE syncAccountId = :accountId")
    suspend fun deleteForAccount(accountId: String)
}

@Dao
interface SyncDeviceDao {
    @Query("SELECT * FROM sync_devices WHERE accountId = :accountId ORDER BY name COLLATE NOCASE ASC")
    suspend fun getDevicesForAccount(accountId: String): List<SyncDeviceEntity>

    @Query("SELECT * FROM sync_devices WHERE accountId = :accountId AND idHex = :idHex LIMIT 1")
    suspend fun getById(accountId: String, idHex: String): SyncDeviceEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(device: SyncDeviceEntity)

    @Query("DELETE FROM sync_devices WHERE accountId = :accountId")
    suspend fun deleteForAccount(accountId: String)
}

@Dao
interface StagedUploadDao {
    @Query("SELECT * FROM staged_uploads WHERE accountId = :accountId AND clipId = :clipId AND fieldName = :fieldName LIMIT 1")
    suspend fun get(accountId: String, clipId: String, fieldName: String): StagedUploadEntity?

    @Query("SELECT * FROM staged_uploads WHERE accountId = :accountId AND clipId = :clipId")
    suspend fun getForClip(accountId: String, clipId: String): List<StagedUploadEntity>

    @Query("SELECT * FROM staged_uploads WHERE accountId = :accountId")
    suspend fun getForAccount(accountId: String): List<StagedUploadEntity>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(staged: StagedUploadEntity)

    @Query("DELETE FROM staged_uploads WHERE accountId = :accountId AND clipId = :clipId")
    suspend fun deleteForClip(accountId: String, clipId: String)

    @Query("DELETE FROM staged_uploads WHERE accountId = :accountId AND clipId = :clipId AND fieldName = :fieldName")
    suspend fun deleteField(accountId: String, clipId: String, fieldName: String)

    @Query("DELETE FROM staged_uploads WHERE accountId = :accountId")
    suspend fun deleteForAccount(accountId: String)
}

@Dao
interface PendingFileRemovalDao {
    @Query("SELECT * FROM pending_file_removals WHERE accountId = :accountId")
    suspend fun getForAccount(accountId: String): List<PendingFileRemovalEntity>

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun insert(removal: PendingFileRemovalEntity)

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun insertAll(removals: List<PendingFileRemovalEntity>)

    @Query("DELETE FROM pending_file_removals WHERE accountId = :accountId AND fileIdHex = :fileIdHex")
    suspend fun delete(accountId: String, fileIdHex: String)

    @Query("DELETE FROM pending_file_removals WHERE accountId = :accountId")
    suspend fun deleteForAccount(accountId: String)
}

@Database(
    entities = [
        ClipEntity::class,
        SnippetEntity::class,
        QuicklinkEntity::class,
        SyncDeviceEntity::class,
        StagedUploadEntity::class,
        PendingFileRemovalEntity::class,
    ],
    version = 4,
    exportSchema = true,
)
abstract class YankDatabase : RoomDatabase() {
    abstract fun clipDao(): ClipDao
    abstract fun snippetDao(): SnippetDao
    abstract fun quicklinkDao(): QuicklinkDao
    abstract fun syncDeviceDao(): SyncDeviceDao
    abstract fun stagedUploadDao(): StagedUploadDao
    abstract fun pendingFileRemovalDao(): PendingFileRemovalDao

    companion object {
        const val DATABASE_NAME = "yank.db"

        val MIGRATION_1_2: Migration = object : Migration(1, 2) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE clips ADD COLUMN textFilename TEXT")
                db.execSQL("ALTER TABLE clips ADD COLUMN bookmarkedAtMs INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE clips ADD COLUMN tagsAtMs INTEGER NOT NULL DEFAULT 0")
                db.execSQL("UPDATE clips SET bookmarkedAtMs = modifiedAtMs, tagsAtMs = modifiedAtMs")
                db.execSQL("ALTER TABLE clips ADD COLUMN pendingDeleteAtMs INTEGER")
                db.execSQL("ALTER TABLE clips ADD COLUMN syncAccountId TEXT")
                db.execSQL("ALTER TABLE clips ADD COLUMN localRevision INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE clips ADD COLUMN rejectedRevision INTEGER")
                db.execSQL("ALTER TABLE clips ADD COLUMN rejectedMaxRecordBytes INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE clips ADD COLUMN rejectedMaxFileBytes INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE clips ADD COLUMN remoteClipJson TEXT")
                db.execSQL("DROP INDEX IF EXISTS index_clips_deletedAtMs_isPinned_timestampMs")
                db.execSQL(
                    "CREATE INDEX IF NOT EXISTS index_clips_deletedAtMs_pendingDeleteAtMs_isPinned_timestampMs ON clips(deletedAtMs, pendingDeleteAtMs, isPinned, timestampMs)",
                )
                db.execSQL("CREATE INDEX IF NOT EXISTS index_clips_syncAccountId_dirty ON clips(syncAccountId, dirty)")

                db.execSQL("DROP TABLE IF EXISTS snippets")
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS snippets (
                        id TEXT NOT NULL PRIMARY KEY,
                        syncAccountId TEXT NOT NULL,
                        name TEXT NOT NULL,
                        nameChangedAtMs INTEGER NOT NULL,
                        keyword TEXT,
                        keywordChangedAtMs INTEGER NOT NULL,
                        text TEXT NOT NULL,
                        textChangedAtMs INTEGER NOT NULL,
                        createdAtMs INTEGER NOT NULL,
                        deleted INTEGER NOT NULL,
                        deletedChangedAtMs INTEGER NOT NULL,
                        syncPosition INTEGER NOT NULL
                    )
                    """.trimIndent(),
                )
                db.execSQL("CREATE INDEX IF NOT EXISTS index_snippets_syncAccountId_deleted_name ON snippets(syncAccountId, deleted, name)")

                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS sync_devices (
                        accountId TEXT NOT NULL,
                        idHex TEXT NOT NULL,
                        name TEXT NOT NULL,
                        nameChangedAt INTEGER NOT NULL,
                        platform TEXT NOT NULL,
                        platformChangedAt INTEGER NOT NULL,
                        requestHashBase64 TEXT,
                        requestHashChangedAt INTEGER NOT NULL,
                        syncPosition INTEGER NOT NULL,
                        PRIMARY KEY(accountId, idHex)
                    )
                    """.trimIndent(),
                )

                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS staged_uploads (
                        accountId TEXT NOT NULL,
                        clipId TEXT NOT NULL,
                        fieldName TEXT NOT NULL,
                        contentSha256Hex TEXT NOT NULL,
                        contentLength INTEGER NOT NULL,
                        fileIdHex TEXT NOT NULL,
                        descriptorJson TEXT NOT NULL,
                        uploaded INTEGER NOT NULL,
                        PRIMARY KEY(accountId, clipId, fieldName)
                    )
                    """.trimIndent(),
                )

                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS pending_file_removals (
                        accountId TEXT NOT NULL,
                        fileIdHex TEXT NOT NULL,
                        PRIMARY KEY(accountId, fileIdHex)
                    )
                    """.trimIndent(),
                )
            }
        }

        /** Adds the Saved group to snippets and the table for Saved links. Every existing row stays. */
        val MIGRATION_2_3: Migration = object : Migration(2, 3) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE snippets ADD COLUMN groupName TEXT")
                db.execSQL("ALTER TABLE snippets ADD COLUMN groupChangedAtMs INTEGER NOT NULL DEFAULT 0")
                // A zero position makes the next inventory fetch each snippet again, so its group arrives.
                db.execSQL("UPDATE snippets SET syncPosition = 0")
                db.execSQL(
                    """
                    CREATE TABLE IF NOT EXISTS quicklinks (
                        id TEXT NOT NULL PRIMARY KEY,
                        syncAccountId TEXT NOT NULL,
                        name TEXT NOT NULL,
                        nameChangedAtMs INTEGER NOT NULL,
                        keyword TEXT,
                        keywordChangedAtMs INTEGER NOT NULL,
                        groupName TEXT,
                        groupChangedAtMs INTEGER NOT NULL,
                        address TEXT NOT NULL,
                        addressChangedAtMs INTEGER NOT NULL,
                        createdAtMs INTEGER NOT NULL,
                        deleted INTEGER NOT NULL,
                        deletedChangedAtMs INTEGER NOT NULL,
                        syncPosition INTEGER NOT NULL
                    )
                    """.trimIndent(),
                )
                db.execSQL("CREATE INDEX IF NOT EXISTS index_quicklinks_syncAccountId_deleted_name ON quicklinks(syncAccountId, deleted, name)")
            }
        }

        /** Lets Saved items be written here: a mark for the ones the server has not seen. Every existing row stays. */
        val MIGRATION_3_4: Migration = object : Migration(3, 4) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE snippets ADD COLUMN dirty INTEGER NOT NULL DEFAULT 0")
                db.execSQL("ALTER TABLE quicklinks ADD COLUMN dirty INTEGER NOT NULL DEFAULT 0")
            }
        }

        fun create(context: Context): YankDatabase {
            return Room.databaseBuilder(
                context.applicationContext,
                YankDatabase::class.java,
                DATABASE_NAME,
            )
                .addMigrations(MIGRATION_1_2, MIGRATION_2_3, MIGRATION_3_4)
                .build()
        }
    }
}
