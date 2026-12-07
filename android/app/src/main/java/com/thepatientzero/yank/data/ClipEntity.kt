// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey

@Entity(
    tableName = "clips",
    indices = [
        Index(value = ["deletedAtMs", "pendingDeleteAtMs", "isPinned", "timestampMs"]),
        Index(value = ["dirty"]),
        Index(value = ["syncAccountId", "dirty"]),
    ],
)
data class ClipEntity(
    @PrimaryKey val id: String,
    val type: String,
    val textContent: String?,
    val textFilename: String? = null,
    val imageFilename: String?,
    val imageSha256: String?,
    val sourceApp: String?,
    val sourcePackage: String?,
    val timestampMs: Long,
    val modifiedAtMs: Long,
    val pinnedAtMs: Long,
    val bookmarkedAtMs: Long = modifiedAtMs,
    val tagsAtMs: Long = modifiedAtMs,
    val isPinned: Boolean,
    val isBookmarked: Boolean,
    val deletedAtMs: Long?,
    val pendingDeleteAtMs: Long? = null,
    val deviceOrigin: String,
    val syncAccountId: String? = null,
    val syncPosition: Long,
    val dirty: Boolean,
    val localRevision: Long = 0L,
    val rejectedRevision: Long? = null,
    val rejectedMaxRecordBytes: Long = 0L,
    val rejectedMaxFileBytes: Long = 0L,
    val fileDescriptorJson: String?,
    val remoteClipJson: String? = null,
)

/** What a text item and a link share in Saved. */
interface SavedFields {
    val name: String
    val nameChangedAtMs: Long
    val keyword: String?
    val keywordChangedAtMs: Long
    val group: String?
    val groupChangedAtMs: Long
    val deleted: Boolean
    val deletedChangedAtMs: Long

    /** The position of the item on the server when it was last synced; 0 before then. */
    val syncPosition: Long

    /** True while the item holds a change the server has not seen. */
    val dirty: Boolean
}

@Entity(
    tableName = "snippets",
    indices = [Index(value = ["syncAccountId", "deleted", "name"])],
)
data class SnippetEntity(
    @PrimaryKey val id: String,
    val syncAccountId: String,
    override val name: String,
    override val nameChangedAtMs: Long,
    override val keyword: String?,
    override val keywordChangedAtMs: Long,
    @ColumnInfo(name = "groupName") override val group: String?,
    override val groupChangedAtMs: Long,
    val text: String,
    val textChangedAtMs: Long,
    val createdAtMs: Long,
    override val deleted: Boolean,
    override val deletedChangedAtMs: Long,
    override val syncPosition: Long,
    override val dirty: Boolean = false,
) : SavedFields

/** A link in Saved. Its address may hold a {query} blank. */
@Entity(
    tableName = "quicklinks",
    indices = [Index(value = ["syncAccountId", "deleted", "name"])],
)
data class QuicklinkEntity(
    @PrimaryKey val id: String,
    val syncAccountId: String,
    override val name: String,
    override val nameChangedAtMs: Long,
    override val keyword: String?,
    override val keywordChangedAtMs: Long,
    @ColumnInfo(name = "groupName") override val group: String?,
    override val groupChangedAtMs: Long,
    val address: String,
    val addressChangedAtMs: Long,
    val createdAtMs: Long,
    override val deleted: Boolean,
    override val deletedChangedAtMs: Long,
    override val syncPosition: Long,
    override val dirty: Boolean = false,
) : SavedFields

@Entity(
    tableName = "sync_devices",
    primaryKeys = ["accountId", "idHex"],
)
data class SyncDeviceEntity(
    val accountId: String,
    val idHex: String,
    val name: String,
    val nameChangedAt: Long,
    val platform: String,
    val platformChangedAt: Long,
    val requestHashBase64: String?,
    val requestHashChangedAt: Long,
    val syncPosition: Long,
)

@Entity(
    tableName = "staged_uploads",
    primaryKeys = ["accountId", "clipId", "fieldName"],
)
data class StagedUploadEntity(
    val accountId: String,
    val clipId: String,
    val fieldName: String,
    val contentSha256Hex: String,
    val contentLength: Long,
    val fileIdHex: String,
    val descriptorJson: String,
    val uploaded: Boolean,
)

@Entity(
    tableName = "pending_file_removals",
    primaryKeys = ["accountId", "fileIdHex"],
)
data class PendingFileRemovalEntity(
    val accountId: String,
    val fileIdHex: String,
)
