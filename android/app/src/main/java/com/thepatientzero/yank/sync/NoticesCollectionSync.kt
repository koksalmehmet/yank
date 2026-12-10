// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.util.Log
import androidx.room.withTransaction
import com.thepatientzero.yank.data.NoticeEntity
import com.thepatientzero.yank.data.StoredSyncConfig
import com.thepatientzero.yank.data.YankDatabase
import com.thepatientzero.yank.data.takeCharacters
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull
import java.util.concurrent.ConcurrentHashMap

/**
 * Syncs the `notices` collection: short messages between a person's own devices, as `docs/SYNC-ITEMS.md` "Notices" says.
 * A notice never changes once written. It ends by deletion, which is kept for good.
 */
internal class NoticesCollectionSync(
    private val engine: SyncEngine,
    private val database: YankDatabase,
    private val http: SyncHttpClient,
) {
    private val dao = database.noticeDao()

    /** The server position of each record this build could not read, so it is fetched once and not again until the server changes it. */
    private val unreadable = ConcurrentHashMap<String, Long>()

    private fun unreadableKey(accountId: String, idHex: String) = "$accountId/$idHex"

    suspend fun needsFetch(config: StoredSyncConfig, entry: RecordInventoryEntry): Boolean {
        val skipped = unreadable[unreadableKey(config.accountIdHex, entry.id)]
        if (skipped != null && skipped >= entry.position) return false
        val local = dao.getById(entry.id) ?: return true
        return local.syncAccountId != config.accountIdHex || local.syncPosition < entry.position
    }

    /** Takes a notice, or the deletion of one, from the server. A record this build cannot read is left alone. */
    suspend fun mergeRemote(config: StoredSyncConfig, idHex: String, position: Long, item: JsonObject) {
        val accountId = config.accountIdHex
        val deletedAt = (item[DELETED_AT] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
        val notice = item[NOTICE] as? JsonObject
        if (deletedAt == null && notice == null) {
            Log.w(TAG, "Ignoring a malformed notice $idHex")
            unreadable[unreadableKey(accountId, idHex)] = position
            return
        }
        withContext(Dispatchers.IO) {
            database.withTransaction {
                val existing = dao.getById(idHex)?.takeIf { it.syncAccountId == accountId || it.syncAccountId.isEmpty() }
                val syncPosition = maxOf(existing?.syncPosition ?: 0L, position)
                when {
                    deletedAt != null -> dao.upsert(
                        (existing ?: tombstone(idHex, accountId)).copy(
                            syncAccountId = accountId,
                            deletedAtMs = existing?.deletedAtMs ?: deletedAt,
                            syncPosition = syncPosition,
                            dirty = false,
                        ),
                    )
                    existing != null -> dao.upsert(existing.copy(syncAccountId = accountId, syncPosition = syncPosition))
                    else -> parse(idHex, accountId, notice!!, syncPosition)?.let { dao.upsert(it) } ?: run {
                        Log.w(TAG, "Ignoring a notice $idHex this build cannot read")
                        unreadable[unreadableKey(accountId, idHex)] = position
                    }
                }
            }
        }
    }

    /** Uploads the notices this phone wrote and the deletions of the ones that ran out. True when one could not go. */
    suspend fun pushDirty(config: StoredSyncConfig, info: ServerInfo): Boolean {
        var hadIssues = false
        for (entity in dao.getDirtyForAccount(config.accountIdHex)) {
            if (!pushOne(config, info, entity.id)) hadIssues = true
        }
        return hadIssues
    }

    private suspend fun pushOne(config: StoredSyncConfig, info: ServerInfo, idHex: String): Boolean {
        try {
            repeat(PUSH_ATTEMPTS) {
                val local = dao.getById(idHex) ?: return true
                if (!local.dirty) return true
                val sealed = seal(config, local)
                if (sealed.ciphertext.size.toLong() > info.maxRecordBytes) {
                    Log.w(TAG, "Notice $idHex is larger than the server takes")
                    return false
                }
                try {
                    val position = http.putRecord(
                        serverAddress = config.serverAddress,
                        keys = config.accountKeys,
                        collection = COLLECTION,
                        idHex = idHex,
                        writeSalt = sealed.writeSalt,
                        ciphertext = sealed.ciphertext,
                        basedOnPosition = local.syncPosition.takeIf { it > 0L },
                    )
                    withContext(Dispatchers.IO) {
                        database.withTransaction {
                            val latest = dao.getById(idHex) ?: return@withTransaction
                            dao.upsert(latest.copy(syncPosition = position, dirty = latest.isDeleted != local.isDeleted))
                        }
                    }
                    return true
                } catch (conflict: SyncHttpException) {
                    if (conflict.statusCode != STATUS_PRECONDITION_FAILED) throw conflict
                    val current = conflict.conflictRecord ?: http.getRecord(config.serverAddress, config.accountKeys, COLLECTION, idHex)
                    if (!engine.applyRemoteRecord(config, info, current)) return false
                }
            }
            return false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            if (engine.isFatalSyncHttpError(error)) throw error
            engine.noteUploadFailure(error)
            Log.w(TAG, "Notice upload failed for $idHex: ${error.message}")
            return false
        } catch (error: Exception) {
            Log.w(TAG, "Notice upload failed for $idHex: ${error.message}")
            return false
        }
    }

    fun seal(config: StoredSyncConfig, notice: NoticeEntity): SealedRecord {
        val item = if (notice.isDeleted) {
            JsonObject(mapOf(DELETED_AT to JsonPrimitive(notice.deletedAtMs)))
        } else {
            JsonObject(mapOf(NOTICE to noticeJson(notice)))
        }
        val envelope = JsonObject(
            mapOf("v" to JsonPrimitive(1), "files" to JsonObject(emptyMap()), "item" to item),
        )
        return SyncCrypto.sealRecord(
            jsonBytes = SyncEngine.canonicalJson(envelope).toByteArray(Charsets.UTF_8),
            accountId = config.accountKeys.accountId,
            dataKey = config.accountKeys.dataKey,
            collection = COLLECTION,
            recordId = SyncCrypto.hexDecode(notice.id),
        )
    }

    /** Marks every notice that ran out as deleted, so the next upload ends it on the server. Every device does this. */
    suspend fun deleteExpired(config: StoredSyncConfig, nowMs: Long) {
        withContext(Dispatchers.IO) {
            database.withTransaction {
                for (notice in dao.getExpired(config.accountIdHex, nowMs)) {
                    dao.upsert(clearedOf(notice, nowMs))
                }
            }
        }
    }

    /** The notices to show now: unexpired, addressed to this phone or to every device, of a kind a phone shows, not shown yet. */
    suspend fun toShow(config: StoredSyncConfig, nowMs: Long): List<NoticeEntity> =
        dao.getUnexpired(config.accountIdHex, nowMs).filter { notice ->
            !notice.shown && notice.type in SHOWN_TYPES &&
                (notice.toDevice == null || notice.toDevice == config.deviceIdHex) &&
                notice.fromDevice != config.deviceIdHex &&
                notice.effectiveExpiresMs() > nowMs
        }

    suspend fun markShown(notice: NoticeEntity) {
        withContext(Dispatchers.IO) {
            database.withTransaction {
                dao.getById(notice.id)?.let { dao.upsert(it.copy(shown = true)) }
            }
        }
    }

    /** Writes a notice from this phone. The next sync uploads it. */
    suspend fun create(config: StoredSyncConfig, notice: NoticeEntity) {
        withContext(Dispatchers.IO) { dao.upsert(notice.copy(syncAccountId = config.accountIdHex, dirty = true)) }
    }

    private fun clearedOf(notice: NoticeEntity, nowMs: Long): NoticeEntity = notice.copy(
        deletedAtMs = nowMs,
        title = null,
        body = null,
        text = null,
        detailJson = null,
        dirty = true,
    )

    private fun tombstone(idHex: String, accountId: String) = NoticeEntity(
        id = idHex,
        syncAccountId = accountId,
        deletedAtMs = null,
        type = "",
        fromDevice = "",
        toDevice = null,
        createdAtMs = 0L,
        expiresAtMs = 0L,
        title = null,
        body = null,
        text = null,
        detailJson = null,
        syncPosition = 0L,
        dirty = false,
        shown = true,
    )

    private fun parse(idHex: String, accountId: String, notice: JsonObject, position: Long): NoticeEntity? {
        val type = notice.string("type")?.takeIf { it.isNotEmpty() } ?: return null
        val from = notice.string("from") ?: return null
        val createdAt = notice.long("createdAt") ?: return null
        val expires = notice.long("expires") ?: return null
        return NoticeEntity(
            id = idHex,
            syncAccountId = accountId,
            deletedAtMs = null,
            type = type,
            fromDevice = from,
            toDevice = notice.string("to"),
            createdAtMs = createdAt,
            expiresAtMs = expires,
            title = notice.string("title")?.takeCharacters(NoticeEntity.MAX_TITLE),
            body = notice.string("body")?.takeCharacters(NoticeEntity.MAX_BODY),
            text = notice.string("text")?.takeCharacters(NoticeEntity.MAX_TEXT),
            detailJson = (notice["detail"] as? JsonObject)?.let { SyncEngine.canonicalJson(it) },
            syncPosition = position,
            dirty = false,
            shown = false,
        )
    }

    private fun noticeJson(notice: NoticeEntity): JsonObject {
        val fields = linkedMapOf<String, JsonElement>(
            "type" to JsonPrimitive(notice.type),
            "from" to JsonPrimitive(notice.fromDevice),
            "createdAt" to JsonPrimitive(notice.createdAtMs),
            "expires" to JsonPrimitive(notice.expiresAtMs),
        )
        notice.toDevice?.let { fields["to"] = JsonPrimitive(it) }
        notice.title?.let { fields["title"] = JsonPrimitive(it) }
        notice.body?.let { fields["body"] = JsonPrimitive(it) }
        notice.text?.let { fields["text"] = JsonPrimitive(it) }
        notice.detailJson?.let { fields["detail"] = notice.detail() }
        return JsonObject(fields)
    }

    private fun JsonObject.string(key: String): String? =
        (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun JsonObject.long(key: String): Long? = (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull

    companion object {
        const val COLLECTION = "notices"
        private const val TAG = "YankNoticesSync"
        private const val NOTICE = "notice"
        private const val DELETED_AT = "deletedAt"
        private const val PUSH_ATTEMPTS = 2
        private const val STATUS_PRECONDITION_FAILED = 412

        /** The kinds of notice a phone puts on the screen. A phone does not type text; it sends it. */
        private val SHOWN_TYPES = setOf(NoticeEntity.TYPE_KEEP_AWAKE, NoticeEntity.TYPE_MEETING)
    }
}
