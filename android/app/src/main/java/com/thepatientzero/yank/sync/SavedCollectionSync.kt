// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.util.Log
import androidx.room.withTransaction
import com.thepatientzero.yank.data.PendingFileRemovalEntity
import com.thepatientzero.yank.data.SavedFileStore
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.StoredSyncConfig
import com.thepatientzero.yank.data.YankDatabase
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * Syncs the `saved` collection: notes, pages, meetings and files. The record shape is `docs/SYNC-ITEMS.md`, "Saved items".
 * The sealed files of a record go up and come down through the same file route as the files of clips.
 */
internal class SavedCollectionSync(
    private val engine: SyncEngine,
    private val database: YankDatabase,
    private val http: SyncHttpClient,
    private val files: SavedFileStore,
) {
    private val dao = database.savedItemDao()
    private val stagedUploadDao = database.stagedUploadDao()
    private val pendingFileRemovalDao = database.pendingFileRemovalDao()
    private val json = Json { ignoreUnknownKeys = true }

    /** The server position of each record this build could not read, so it is fetched once and not again until the server changes it. */
    private val unreadable = ConcurrentHashMap<String, Long>()

    private fun unreadableKey(accountId: String, idHex: String) = "$accountId/$idHex"

    /** True when the server holds a newer copy of the record than this phone does, or this phone has none. */
    suspend fun needsFetch(config: StoredSyncConfig, entry: RecordInventoryEntry): Boolean {
        val skipped = unreadable[unreadableKey(config.accountIdHex, entry.id)]
        if (skipped != null && skipped >= entry.position) return false
        val local = dao.getById(entry.id) ?: return true
        return local.syncAccountId != config.accountIdHex || local.syncPosition < entry.position
    }

    /**
     * Merges a record from the server into this phone's copy and fetches the files it names. A record this build cannot read
     * is left alone. False when a file could not be fetched, so the sync tries again.
     */
    suspend fun mergeRemote(
        config: StoredSyncConfig,
        info: ServerInfo,
        idHex: String,
        position: Long,
        item: JsonObject,
        filesObj: JsonObject,
    ): Boolean {
        val remote = (item["saved"] as? JsonObject)?.let { SavedRecord.fromItem(idHex, it) }
        if (remote == null) {
            Log.w(TAG, "Ignoring a malformed saved record $idHex")
            unreadable[unreadableKey(config.accountIdHex, idHex)] = position
            return true
        }
        if (remote.isKnownKind && !filesObj.keys.all { it in remote.fileNames }) {
            Log.w(TAG, "Ignoring saved record $idHex: it names a file its kind does not carry")
            unreadable[unreadableKey(config.accountIdHex, idHex)] = position
            return true
        }
        val accountId = config.accountIdHex
        val before = dao.getById(idHex)?.takeIf { it.syncAccountId == accountId || it.syncAccountId.isEmpty() }
        val estimate = before?.record()?.let { SavedRecord.reconcile(it, remote) } ?: remote
        val descriptors = descriptorsFor(before?.filesJson, filesObj)

        val downloaded = linkedMapOf<String, File>()
        try {
            for (name in estimate.fileNames) {
                val descriptor = engine.parseFileDescriptor(descriptors[name] as? JsonObject) ?: continue
                if (name == SavedRecord.FILE_CONTENT && descriptor.length > AUTO_DOWNLOAD_BYTES) continue
                val sha = SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(descriptor.sha256))
                if (files.has(idHex, name, descriptor.length, sha)) continue
                downloaded[name] = engine.downloadAndOpenFileToTemp(config, info, descriptor, maxBytesFor(name))
            }
            withContext(Dispatchers.IO) {
                database.withTransaction {
                    val current = dao.getById(idHex)?.takeIf { it.syncAccountId == accountId || it.syncAccountId.isEmpty() }
                    val local = current?.record()
                    val merged = if (local != null) SavedRecord.reconcile(local, remote) else remote
                    val keptDescriptors = JsonObject(descriptors.filterKeys { it in merged.fileNames })
                    dao.upsert(
                        SavedItemEntity.of(
                            record = merged,
                            accountId = accountId,
                            filesJson = keptDescriptors.takeIf { it.isNotEmpty() }?.let { SyncEngine.canonicalJson(it) },
                            syncPosition = maxOf(current?.syncPosition ?: 0L, position),
                            dirty = current?.dirty == true || (local != null && merged != remote),
                        ),
                    )
                    if (merged.isDeleted) {
                        files.deleteAll(idHex)
                    } else {
                        for ((name, temp) in downloaded) files.receive(temp, idHex, name)
                    }
                }
            }
        } finally {
            downloaded.values.forEach { it.delete() }
        }
        return true
    }

    /** Fetches one file of a record the person opened, such as a large file that sync left on the server. */
    suspend fun download(config: StoredSyncConfig, info: ServerInfo, idHex: String, name: String) {
        val entity = dao.getById(idHex) ?: throw IllegalStateException("No such Saved item")
        val descriptor = engine.parseFileDescriptor(parseObject(entity.filesJson)[name] as? JsonObject)
            ?: throw IllegalStateException("The server holds no copy of this file")
        val temp = engine.downloadAndOpenFileToTemp(config, info, descriptor, maxBytesFor(name))
        try {
            files.receive(temp, idHex, name)
        } finally {
            temp.delete()
        }
    }

    /** Uploads every record that holds a change the server has not seen. True when one could not go. */
    suspend fun pushDirty(config: StoredSyncConfig, info: ServerInfo): Boolean {
        val accountId = config.accountIdHex
        dao.adoptLocal(accountId)
        var hadIssues = false
        for (entity in dao.getDirtyForAccount(accountId)) {
            if (!pushOne(config, info, entity.id)) hadIssues = true
        }
        return hadIssues
    }

    /** Writes one record. When another device wrote it first, the server's copy is merged in and the write is tried again. */
    private suspend fun pushOne(config: StoredSyncConfig, info: ServerInfo, idHex: String): Boolean {
        try {
            repeat(PUSH_ATTEMPTS) {
                val local = dao.getById(idHex) ?: return true
                if (!local.dirty) return true
                val record = local.record()
                if (record == null) {
                    Log.w(TAG, "Saved record $idHex is unreadable and stays where it is")
                    return true
                }
                val filesObj = filesForUpload(config, info, local, record)
                    ?: return true // A file of the record is not on this phone yet; it is offered again once it is.
                val envelope = JsonObject(
                    mapOf(
                        "v" to JsonPrimitive(1),
                        "files" to JsonObject(filesObj),
                        "item" to JsonObject(mapOf("saved" to record.item)),
                    ),
                )
                val sealed = SyncCrypto.sealRecord(
                    jsonBytes = SyncEngine.canonicalJson(envelope).toByteArray(Charsets.UTF_8),
                    accountId = config.accountKeys.accountId,
                    dataKey = config.accountKeys.dataKey,
                    collection = COLLECTION,
                    recordId = SyncCrypto.hexDecode(idHex),
                )
                if (sealed.ciphertext.size.toLong() > info.maxRecordBytes) {
                    Log.w(TAG, "Saved record $idHex is larger than the server takes")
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
                    markUploaded(config, local, filesObj, position)
                    return true
                } catch (conflict: SyncHttpException) {
                    if (conflict.statusCode != STATUS_PRECONDITION_FAILED) throw conflict
                    val current = conflict.conflictRecord
                        ?: http.getRecord(config.serverAddress, config.accountKeys, COLLECTION, idHex)
                    if (!engine.applyRemoteRecord(config, info, current)) return false
                }
            }
            return false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: SyncHttpException) {
            if (engine.isFatalSyncHttpError(error)) throw error
            engine.noteUploadFailure(error)
            Log.w(TAG, "Saved upload failed for $idHex: ${error.message}")
            return false
        } catch (error: Exception) {
            Log.w(TAG, "Saved upload failed for $idHex: ${error.message}")
            return false
        }
    }

    /**
     * The `files` object of the envelope: a descriptor for every file the record names, sealed and uploaded now when the file
     * is on this phone, and kept as the server has it when the file is not. Null when a named file is nowhere.
     */
    private suspend fun filesForUpload(
        config: StoredSyncConfig,
        info: ServerInfo,
        local: SavedItemEntity,
        record: SavedRecord,
    ): Map<String, JsonElement>? {
        val known = parseObject(local.filesJson)
        val result = linkedMapOf<String, JsonElement>()
        for (name in record.fileNames) {
            val file = files.fileFor(local.id, name)
            if (file.isFile) {
                result[name] = engine.ensureFileDescriptorForUpload(
                    config = config,
                    info = info,
                    clipId = local.id,
                    fieldName = name,
                    localFile = file,
                    existingDescObj = known[name] as? JsonObject,
                )
            } else {
                result[name] = known[name] ?: return null
            }
        }
        return result
    }

    /** Notes the position of an uploaded record, clears its mark unless it changed again meanwhile, and retires old files. */
    private suspend fun markUploaded(
        config: StoredSyncConfig,
        sent: SavedItemEntity,
        filesObj: Map<String, JsonElement>,
        position: Long,
    ) {
        val newIds = idsOf(JsonObject(filesObj))
        val retiredIds = idsOf(parseObject(sent.filesJson)) - newIds
        val staged = stagedUploadDao.getForClip(config.accountIdHex, sent.id)
        val obsoleteStaged = staged.filter { it.uploaded && it.fileIdHex !in newIds }.map { it.fileIdHex }
        val toRetire = (retiredIds + obsoleteStaged).distinct()
        withContext(Dispatchers.IO) {
            database.withTransaction {
                if (toRetire.isNotEmpty()) {
                    pendingFileRemovalDao.insertAll(toRetire.map { PendingFileRemovalEntity(config.accountIdHex, it) })
                }
                stagedUploadDao.deleteForClip(config.accountIdHex, sent.id)
                val latest = dao.getById(sent.id) ?: return@withTransaction
                dao.upsert(
                    latest.copy(
                        syncPosition = position,
                        filesJson = filesObj.takeIf { it.isNotEmpty() }?.let { SyncEngine.canonicalJson(JsonObject(it)) },
                        dirty = latest.itemJson != sent.itemJson,
                    ),
                )
            }
            for (entry in staged) engine.stagedSealedFile(entry.fileIdHex).delete()
            if (sent.deleted) files.deleteAll(sent.id)
        }
    }

    /** The descriptors a merged record names: what the server just sent, over what this phone held. */
    private fun descriptorsFor(heldJson: String?, remoteFiles: JsonObject): Map<String, JsonElement> =
        parseObject(heldJson) + remoteFiles

    private fun idsOf(descriptors: JsonObject): Set<String> = descriptors.values.mapNotNull { element ->
        val id = ((element as? JsonObject)?.get("id") as? JsonPrimitive)?.content ?: return@mapNotNull null
        runCatching { SyncCrypto.hexEncode(SyncCrypto.base64UrlDecode(id)) }.getOrNull()
    }.toSet()

    private fun parseObject(raw: String?): JsonObject {
        if (raw.isNullOrBlank()) return JsonObject(emptyMap())
        return runCatching { json.parseToJsonElement(raw).jsonObject }.getOrDefault(JsonObject(emptyMap()))
    }

    /** A page's text and a meeting's transcript have fixed limits. A file's limit is the server's, which is checked first. */
    private fun maxBytesFor(name: String): Long = when (name) {
        SavedRecord.FILE_TEXT -> SavedRecord.MAX_PAGE_TEXT_BYTES.toLong()
        SavedRecord.FILE_TRANSCRIPT -> SavedRecord.MAX_TRANSCRIPT_BYTES.toLong()
        else -> Long.MAX_VALUE
    }

    companion object {
        const val COLLECTION = "saved"
        private const val TAG = "YankSavedSync"
        private const val PUSH_ATTEMPTS = 3
        private const val STATUS_PRECONDITION_FAILED = 412

        /** A file larger than this stays on the server until the person opens it. */
        const val AUTO_DOWNLOAD_BYTES = 32L * 1024L * 1024L
    }
}
