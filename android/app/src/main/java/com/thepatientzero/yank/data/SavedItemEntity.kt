// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

/**
 * A note, page, meeting or file of Saved, as the `saved` collection carries it. [itemJson] is the whole `saved` object of the
 * record with its field clocks; the other columns are copies of what lists and duplicate checks look up.
 */
@Entity(
    tableName = "saved_items",
    indices = [Index(value = ["syncAccountId", "deleted", "kind"])],
)
data class SavedItemEntity(
    @PrimaryKey val id: String,
    val syncAccountId: String,
    val kind: String,
    val name: String,
    @ColumnInfo(name = "groupName") val group: String?,
    val keyword: String?,
    val deleted: Boolean,
    val createdAtMs: Long,
    /** When the record last changed anywhere. */
    val updatedAtMs: Long,
    /** A page's address. */
    val address: String?,
    /** A file's SHA-256. */
    val sha256: String?,
    /** A file that stays. False for a file clip, which "Keep clips for" deletes. */
    val kept: Boolean,
    val itemJson: String,
    /** The file descriptors the server record carries, by file name, kept so a rewrite names the same files. */
    val filesJson: String?,
    val syncPosition: Long,
    /** True while the record holds a change the server has not seen. */
    val dirty: Boolean,
) {
    /** The record, or null when the stored JSON is not a record of Saved. */
    fun record(): SavedRecord? {
        val item = runCatching { Json.parseToJsonElement(itemJson).jsonObject }.getOrNull() ?: return null
        return SavedRecord.fromItem(id, item)
    }

    companion object {
        fun of(
            record: SavedRecord,
            accountId: String,
            filesJson: String?,
            syncPosition: Long,
            dirty: Boolean,
        ): SavedItemEntity = SavedItemEntity(
            id = record.id,
            syncAccountId = accountId,
            kind = record.kind,
            name = record.displayName,
            group = record.group,
            keyword = record.keyword,
            deleted = record.isDeleted,
            createdAtMs = record.createdAtMs,
            updatedAtMs = record.newestChangeMs,
            address = record.address,
            sha256 = record.sha256,
            kept = record.isKept,
            itemJson = SyncEngine.canonicalJson(record.item),
            filesJson = filesJson,
            syncPosition = syncPosition,
            dirty = dirty,
        )
    }
}

/**
 * A short message between a person's own devices, from the `notices` collection. A notice never changes after it is
 * written; it ends by deletion. [shown] is local: whether this phone has put it on the screen.
 */
@Entity(
    tableName = "notices",
    indices = [Index(value = ["syncAccountId", "expiresAtMs"])],
)
data class NoticeEntity(
    @PrimaryKey val id: String,
    val syncAccountId: String,
    /** Set once the notice is deleted; the record is then kept for good with no content. */
    val deletedAtMs: Long?,
    val type: String,
    val fromDevice: String,
    /** The receiving device, or null for every device. */
    val toDevice: String?,
    val createdAtMs: Long,
    val expiresAtMs: Long,
    val title: String?,
    val body: String?,
    /** What a phone typed, for a notice of type typed-text. */
    val text: String?,
    val detailJson: String?,
    val syncPosition: Long,
    val dirty: Boolean,
    val shown: Boolean,
) {
    val isDeleted: Boolean get() = deletedAtMs != null

    /** The notice's detail object, or empty when there is none. */
    fun detail(): JsonObject =
        detailJson?.let { runCatching { Json.parseToJsonElement(it).jsonObject }.getOrNull() } ?: JsonObject(emptyMap())

    /** When the notice runs out. A notice that asks for more than the limit of its type is held to the limit. */
    fun effectiveExpiresMs(): Long {
        val limit = if (type == TYPE_TYPED_TEXT) TYPED_TEXT_LIFETIME_MS else DEFAULT_LIFETIME_MS
        return minOf(expiresAtMs, createdAtMs + limit)
    }

    companion object {
        const val TYPE_KEEP_AWAKE = "keep-awake"
        const val TYPE_MEETING = "meeting"
        const val TYPE_TYPED_TEXT = "typed-text"

        const val MAX_TITLE = 64
        const val MAX_BODY = 240
        const val MAX_TEXT = 4096
        const val DEFAULT_LIFETIME_MS = 24L * 60L * 60L * 1000L
        const val TYPED_TEXT_LIFETIME_MS = 5L * 60L * 1000L
    }
}
