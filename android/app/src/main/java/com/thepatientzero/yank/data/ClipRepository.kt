// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import android.os.Build
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.room.withTransaction
import com.thepatientzero.yank.sync.SyncCrypto
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.net.URI
import java.net.URISyntaxException
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId

enum class ClipKind { TEXT, LINK, COLOR, CODE, IMAGE }

enum class ClipTimeGroup(val title: String) {
    TODAY("Today"),
    YESTERDAY("Yesterday"),
    EARLIER("Earlier"),
}

data class ClipClassification(
    val kind: ClipKind,
    val swatchColorInt: Int?,
)

sealed interface ClipSaveResult {
    data class Saved(val name: String, val alreadySaved: Boolean, val readPage: String?) : ClipSaveResult

    data class Failed(val message: String) : ClipSaveResult
}

class ClipRepository(
    private val context: Context,
    private val database: YankDatabase,
    private val activeAccountProvider: () -> String? = { null },
) {
    private val clipDao = database.clipDao()
    private val snippetDao = database.snippetDao()
    private val quicklinkDao = database.quicklinkDao()
    private val savedItemDao = database.savedItemDao()
    private val clipsDir: File = File(context.filesDir, CLIPS_DIR_NAME).apply { mkdirs() }
    private val stagingDir: File = File(context.filesDir, STAGING_DIR_NAME).apply { mkdirs() }

    @Volatile
    var lastSelfCopyNonce: String? = null

    val deviceName: String = listOfNotNull(
        Build.MANUFACTURER?.takeIf { it.isNotBlank() }?.replaceFirstChar { it.uppercase() },
        Build.MODEL?.takeIf { it.isNotBlank() },
    ).joinToString(" ").ifBlank { "Android" }

    /** The notes, pages, meetings and files of Saved. */
    val saved = SavedRepository(context, database, activeAccountProvider, ::stagingDirectory, deviceName)

    fun observeLiveClips(): Flow<List<ClipEntity>> = clipDao.observeLiveClips()

    fun observeLiveSnippets(): Flow<List<SnippetEntity>> = snippetDao.observeAllLiveSnippets()

    fun observeLiveQuicklinks(): Flow<List<QuicklinkEntity>> = quicklinkDao.observeAllLiveQuicklinks()

    suspend fun getClipById(id: String): ClipEntity? =
        withContext(Dispatchers.IO) { clipDao.getById(id) }

    fun imageFileFor(filename: String): File = File(clipsDir, filename)

    fun textFileFor(filename: String): File = File(clipsDir, filename)

    fun stagingDirectory(): File = stagingDir.apply { mkdirs() }

    suspend fun textFileContains(clip: ClipEntity, needleLower: String): Boolean = withContext(Dispatchers.IO) {
        val filename = clip.textFilename ?: return@withContext false
        val file = textFileFor(filename)
        if (file.exists()) {
            try {
                return@withContext file.readText(Charsets.UTF_8).lowercase().contains(needleLower)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Unable to search text file $filename for ${clip.id}: ${error.message}", error)
            }
        } else {
            Log.w(TAG, "Text file $filename for ${clip.id} is missing; searching the stored index")
        }
        val index = searchIndexOf(clip) ?: return@withContext false
        index.lowercase().contains(needleLower)
    }

    private fun searchIndexOf(clip: ClipEntity): String? {
        val raw = clip.remoteClipJson ?: return null
        return try {
            val element = Json.parseToJsonElement(raw).jsonObject["searchIndex"] ?: return null
            if (element is JsonNull) null else element.jsonPrimitive.contentOrNull
        } catch (error: Exception) {
            Log.w(TAG, "Unable to read search index for ${clip.id}: ${error.message}")
            null
        }
    }

    suspend fun fullTextFor(clip: ClipEntity): String? = withContext(Dispatchers.IO) {
        val filename = clip.textFilename
        if (filename != null) {
            val file = textFileFor(filename)
            if (file.exists()) {
                return@withContext try {
                    file.readText(Charsets.UTF_8)
                } catch (error: Exception) {
                    Log.w(TAG, "Unable to read text file $filename for ${clip.id}: ${error.message}", error)
                    clip.textContent
                }
            }
        }
        clip.textContent
    }

    suspend fun saveTextClip(
        text: String,
        sourceApp: String?,
        sourcePackage: String? = null,
        dedupWithLatest: Boolean = true,
        explicitId: String? = null,
        timestampMs: Long = System.currentTimeMillis(),
        markDirty: Boolean = true,
    ): ClipEntity? = withContext(Dispatchers.IO) {
        if (text.isBlank()) return@withContext null
        val accountId = activeAccountProvider()
        database.withTransaction {
            if (dedupWithLatest) {
                val latest = clipDao.getLatestLiveClip()
                if (latest != null && latest.type == TYPE_TEXT && fullTextFor(latest) == text) {
                    return@withTransaction null
                }
            }
            val id = explicitId ?: SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH))
            val utf8Bytes = text.toByteArray(Charsets.UTF_8)
            val storedText: String
            val textFilename: String?
            if (utf8Bytes.size > INLINE_TEXT_LIMIT_BYTES) {
                val name = "$id.txt"
                textFileFor(name).writeBytes(utf8Bytes)
                storedText = text.take(PREVIEW_TEXT_LENGTH)
                textFilename = name
            } else {
                storedText = text
                textFilename = null
            }
            val entity = ClipEntity(
                id = id,
                type = TYPE_TEXT,
                textContent = storedText,
                textFilename = textFilename,
                imageFilename = null,
                imageSha256 = null,
                sourceApp = sourceApp,
                sourcePackage = sourcePackage,
                timestampMs = timestampMs,
                modifiedAtMs = timestampMs,
                pinnedAtMs = timestampMs,
                bookmarkedAtMs = timestampMs,
                tagsAtMs = timestampMs,
                isPinned = false,
                isBookmarked = false,
                deletedAtMs = null,
                pendingDeleteAtMs = null,
                deviceOrigin = deviceName,
                syncAccountId = accountId,
                syncPosition = 0L,
                dirty = markDirty && accountId != null,
                localRevision = 1L,
                fileDescriptorJson = null,
                remoteClipJson = null,
            )
            clipDao.upsert(entity)
            entity
        }
    }

    suspend fun saveImageClip(
        bytes: ByteArray,
        title: String?,
        sourceApp: String?,
        sourcePackage: String? = null,
        dedupWithLatest: Boolean = true,
        explicitId: String? = null,
        timestampMs: Long = System.currentTimeMillis(),
        markDirty: Boolean = true,
    ): ClipEntity? = withContext(Dispatchers.IO) {
        if (bytes.isEmpty()) return@withContext null
        val shaHex = SyncCrypto.hexEncode(SyncCrypto.sha256(bytes))
        val accountId = activeAccountProvider()
        database.withTransaction {
            if (dedupWithLatest) {
                val latest = clipDao.getLatestLiveClip()
                if (latest != null && latest.type == TYPE_IMAGE && latest.imageSha256 == shaHex) {
                    return@withTransaction null
                }
            }
            val id = explicitId ?: SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH))
            val ext = detectImageExtension(bytes)
            val filename = "$id.$ext"
            imageFileFor(filename).writeBytes(bytes)
            val entity = ClipEntity(
                id = id,
                type = TYPE_IMAGE,
                textContent = title?.takeIf { it.isNotBlank() },
                textFilename = null,
                imageFilename = filename,
                imageSha256 = shaHex,
                sourceApp = sourceApp,
                sourcePackage = sourcePackage,
                timestampMs = timestampMs,
                modifiedAtMs = timestampMs,
                pinnedAtMs = timestampMs,
                bookmarkedAtMs = timestampMs,
                tagsAtMs = timestampMs,
                isPinned = false,
                isBookmarked = false,
                deletedAtMs = null,
                pendingDeleteAtMs = null,
                deviceOrigin = deviceName,
                syncAccountId = accountId,
                syncPosition = 0L,
                dirty = markDirty && accountId != null,
                localRevision = 1L,
                fileDescriptorJson = null,
                remoteClipJson = null,
            )
            clipDao.upsert(entity)
            entity
        }
    }

    /**
     * Saves a clip to Saved under a name and an optional keyword. Text becomes a text item and an address becomes a
     * link. The next sync uploads it. Returns what the person must fix, or null once it is saved.
     */
    suspend fun saveClipToSaved(clipId: String, name: String, keywordInput: String): String? = withContext(Dispatchers.IO) {
        database.withTransaction {
            val clip = clipDao.getById(clipId)?.takeIf { it.deletedAtMs == null }
                ?: return@withTransaction "That clip is gone."
            val text = SavedContent.textOf(clip) ?: return@withTransaction "Only text and links can be saved."
            val title = name.trim()
            if (title.isEmpty()) return@withTransaction "Give it a name."
            val keyword = SavedContent.keywordFrom(keywordInput)
            if (keyword.any { it.isWhitespace() }) return@withTransaction "A keyword has no spaces."
            if (keyword.isNotEmpty() &&
                (snippetDao.countLiveWithKeyword(keyword) > 0 || quicklinkDao.countLiveWithKeyword(keyword) > 0 ||
                    savedItemDao.countLiveWithKeyword(keyword) > 0)
            ) {
                return@withTransaction "Another Saved item already uses ;$keyword."
            }
            val now = System.currentTimeMillis()
            insertSaved(
                id = SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH)),
                text = text,
                name = title,
                keyword = keyword.ifEmpty { null },
                createdAtMs = now,
                stamp = now,
            )
            null
        }
    }

    suspend fun saveClip(clipId: String): ClipSaveResult = withContext(Dispatchers.IO) {
        val clip = clipDao.getById(clipId)?.takeIf { it.deletedAtMs == null } ?: return@withContext ClipSaveResult.Failed("That clip is gone.")
        if (clip.type == TYPE_IMAGE) return@withContext saveImageClip(clip)
        val text = fullTextFor(clip)?.trim()?.takeIf { it.isNotEmpty() } ?: return@withContext ClipSaveResult.Failed("There is nothing to save.")
        when {
            SavedContent.isLink(text) && SavedRecord.isWebAddress(text) -> {
                val address = LinkCleaner.load(context).clean(text)
                val existing = saved.existingPage(address)
                val page = saved.savePage(address, existing?.name ?: address, readableText = null)
                    ?: return@withContext ClipSaveResult.Failed("Could not save this link.")
                ClipSaveResult.Saved(page.name, alreadySaved = existing != null, readPage = address)
            }
            text.toByteArray(Charsets.UTF_8).size <= SavedRecord.MAX_NOTE_BYTES -> {
                val existing = saved.existingNote(text)
                val note = existing ?: saved.createNote(text) ?: return@withContext ClipSaveResult.Failed("Could not save this text.")
                ClipSaveResult.Saved(note.name, alreadySaved = existing != null, readPage = null)
            }
            else -> saveLongText(text)
        }
    }

    private suspend fun saveImageClip(clip: ClipEntity): ClipSaveResult {
        val filename = clip.imageFilename ?: return ClipSaveResult.Failed("The image is not on this phone.")
        val file = imageFileFor(filename).takeIf { it.isFile } ?: return ClipSaveResult.Failed("The image is not on this phone.")
        val extension = file.extension
        val name = displayTitle(clip).replace('/', '-').takeCharacters(SavedRecord.MAX_NAME_CHARACTERS)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: OCTET_STREAM
        return fileResult(saved.saveLocalFile(file, "$name.$extension", mime, SavedRecord.ORIGIN_SAVE, kept = true))
    }

    private suspend fun saveLongText(text: String): ClipSaveResult {
        val staged = File(stagingDirectory(), "long_text_${SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH))}.txt")
        return try {
            staged.writeText(text, Charsets.UTF_8)
            val name = SavedContent.nameFor(text).replace('/', '-')
            fileResult(saved.saveLocalFile(staged, "$name.txt", TEXT_PLAIN, SavedRecord.ORIGIN_SAVE, kept = true))
        } finally {
            staged.delete()
        }
    }

    private fun fileResult(result: SaveFileResult): ClipSaveResult = when (result) {
        is SaveFileResult.Saved -> ClipSaveResult.Saved(result.item.name, alreadySaved = false, readPage = null)
        is SaveFileResult.AlreadySaved -> ClipSaveResult.Saved(result.item.name, alreadySaved = true, readPage = null)
        is SaveFileResult.Failed -> ClipSaveResult.Failed(result.message)
    }

    /** Adds a text item or a link to Saved, whichever [text] is. It waits for upload. */
    private suspend fun insertSaved(
        id: String,
        text: String,
        name: String,
        keyword: String?,
        createdAtMs: Long,
        stamp: Long,
    ) {
        val accountId = activeAccountProvider().orEmpty()
        if (SavedContent.isLink(text)) {
            quicklinkDao.upsert(
                QuicklinkEntity(
                    id = id,
                    syncAccountId = accountId,
                    name = name,
                    nameChangedAtMs = stamp,
                    keyword = keyword,
                    keywordChangedAtMs = stamp,
                    group = null,
                    groupChangedAtMs = stamp,
                    address = text.trim(),
                    addressChangedAtMs = stamp,
                    createdAtMs = createdAtMs,
                    deleted = false,
                    deletedChangedAtMs = stamp,
                    syncPosition = 0L,
                    dirty = true,
                ),
            )
        } else {
            snippetDao.upsert(
                SnippetEntity(
                    id = id,
                    syncAccountId = accountId,
                    name = name,
                    nameChangedAtMs = stamp,
                    keyword = keyword,
                    keywordChangedAtMs = stamp,
                    group = null,
                    groupChangedAtMs = stamp,
                    text = text,
                    textChangedAtMs = stamp,
                    createdAtMs = createdAtMs,
                    deleted = false,
                    deletedChangedAtMs = stamp,
                    syncPosition = 0L,
                    dirty = true,
                ),
            )
        }
    }

    /** Removes a text item from Saved. It stays as a deletion, with empty content, until it has synced. */
    suspend fun removeSnippet(id: String) = withContext(Dispatchers.IO) {
        database.withTransaction {
            val snippet = snippetDao.getById(id)?.takeIf { !it.deleted } ?: return@withTransaction
            val now = deletionClock(snippet, snippet.textChangedAtMs)
            snippetDao.upsert(
                snippet.copy(
                    name = "",
                    nameChangedAtMs = now,
                    keyword = null,
                    keywordChangedAtMs = now,
                    group = null,
                    groupChangedAtMs = now,
                    text = "",
                    textChangedAtMs = now,
                    deleted = true,
                    deletedChangedAtMs = now,
                    dirty = true,
                ),
            )
        }
    }

    /** Removes a link from Saved. It stays as a deletion, with empty content, until it has synced. */
    suspend fun removeQuicklink(id: String) = withContext(Dispatchers.IO) {
        database.withTransaction {
            val link = quicklinkDao.getById(id)?.takeIf { !it.deleted } ?: return@withTransaction
            val now = deletionClock(link, link.addressChangedAtMs)
            quicklinkDao.upsert(
                link.copy(
                    name = "",
                    nameChangedAtMs = now,
                    keyword = null,
                    keywordChangedAtMs = now,
                    group = null,
                    groupChangedAtMs = now,
                    address = "",
                    addressChangedAtMs = now,
                    deleted = true,
                    deletedChangedAtMs = now,
                    dirty = true,
                ),
            )
        }
    }

    /** A time later than every clock of the item, so that a deletion wins over what other devices hold. */
    private fun deletionClock(item: SavedFields, contentClock: Long): Long = maxOf(
        System.currentTimeMillis(),
        item.nameChangedAtMs + 1L,
        item.keywordChangedAtMs + 1L,
        item.groupChangedAtMs + 1L,
        item.deletedChangedAtMs + 1L,
        contentClock + 1L,
    )

    /**
     * Moves pinned and bookmarked text clips into Saved. A Saved item keeps the clip's id and takes its field times
     * from the clip, so a copy made on another device merges into it. The clip stays, without pin and bookmark.
     * Images and long text cannot become Saved; they keep their pin. Running it again moves only what is new.
     * Returns how many clips moved.
     */
    suspend fun migrateProtectedClipsToSaved(): Int = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        database.withTransaction {
            var moved = 0
            for (clip in clipDao.getProtectedLiveClips()) {
                val text = SavedContent.textOf(clip) ?: continue
                if (snippetDao.getById(clip.id) == null && quicklinkDao.getById(clip.id) == null) {
                    insertSaved(
                        id = clip.id,
                        text = text,
                        name = SavedContent.nameFor(text),
                        keyword = null,
                        createdAtMs = clip.timestampMs,
                        stamp = maxOf(clip.pinnedAtMs, clip.bookmarkedAtMs, clip.tagsAtMs),
                    )
                }
                val releasedAt = maxOf(
                    System.currentTimeMillis(),
                    clip.pinnedAtMs + 1L,
                    clip.bookmarkedAtMs + 1L,
                    clip.tagsAtMs + 1L,
                )
                clipDao.upsert(
                    clip.copy(
                        isPinned = false,
                        isBookmarked = false,
                        pinnedAtMs = releasedAt,
                        bookmarkedAtMs = releasedAt,
                        tagsAtMs = releasedAt,
                        modifiedAtMs = maxOf(clip.modifiedAtMs, releasedAt),
                        dirty = clip.dirty || (activeAccount != null && clip.syncAccountId == activeAccount),
                        localRevision = clip.localRevision + 1L,
                    ),
                )
                moved += 1
            }
            moved
        }
    }

    suspend fun togglePin(id: String): ClipEntity? = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        database.withTransaction {
            val clip = clipDao.getById(id) ?: return@withTransaction null
            if (clip.deletedAtMs != null || clip.pendingDeleteAtMs != null) return@withTransaction null
            val now = maxOf(System.currentTimeMillis(), clip.pinnedAtMs + 1L)
            val shouldSync = activeAccount != null && clip.syncAccountId == activeAccount
            val updated = clip.copy(
                isPinned = !clip.isPinned,
                pinnedAtMs = now,
                dirty = clip.dirty || shouldSync,
                localRevision = clip.localRevision + 1L,
            )
            clipDao.upsert(updated)
            updated
        }
    }

    suspend fun setPinned(ids: Set<String>, pinned: Boolean) = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        database.withTransaction {
            val nowBase = System.currentTimeMillis()
            for (id in ids) {
                val clip = clipDao.getById(id) ?: continue
                if (clip.deletedAtMs != null || clip.pendingDeleteAtMs != null) continue
                if (clip.isPinned == pinned) continue
                val pinnedAt = maxOf(nowBase, clip.pinnedAtMs + 1L)
                val shouldSync = activeAccount != null && clip.syncAccountId == activeAccount
                clipDao.upsert(
                    clip.copy(
                        isPinned = pinned,
                        pinnedAtMs = pinnedAt,
                        dirty = clip.dirty || shouldSync,
                        localRevision = clip.localRevision + 1L,
                    ),
                )
            }
        }
    }

    suspend fun updateText(id: String, newText: String): ClipEntity? = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        database.withTransaction {
            val clip = clipDao.getById(id) ?: return@withTransaction null
            if (clip.deletedAtMs != null || clip.pendingDeleteAtMs != null) return@withTransaction null
            val now = maxOf(System.currentTimeMillis(), clip.modifiedAtMs + 1L)
            val utf8Bytes = newText.toByteArray(Charsets.UTF_8)
            val storedText: String
            val newTextFilename: String?
            if (utf8Bytes.size > INLINE_TEXT_LIMIT_BYTES) {
                val name = "${clip.id}.txt"
                textFileFor(name).writeBytes(utf8Bytes)
                storedText = newText.take(PREVIEW_TEXT_LENGTH)
                newTextFilename = name
            } else {
                clip.textFilename?.let { removeUnreferencedTextFile(it, clip.id) }
                storedText = newText
                newTextFilename = null
            }
            val shouldSync = activeAccount != null && clip.syncAccountId == activeAccount
            val updatedRemoteJson = clip.remoteClipJson?.let { stripRichAndTruncationFields(it) }
            val updated = clip.copy(
                textContent = storedText,
                textFilename = newTextFilename,
                modifiedAtMs = now,
                dirty = clip.dirty || shouldSync,
                localRevision = clip.localRevision + 1L,
                remoteClipJson = updatedRemoteJson,
            )
            clipDao.upsert(updated)
            updated
        }
    }

    suspend fun markPendingDeleteMany(ids: Set<String>): Set<String> = withContext(Dispatchers.IO) {
        if (ids.isEmpty()) return@withContext emptySet()
        database.withTransaction {
            val now = System.currentTimeMillis()
            buildSet {
                for (id in ids) {
                    val clip = clipDao.getById(id) ?: continue
                    if (clip.deletedAtMs != null) continue
                    clipDao.upsert(
                        clip.copy(
                            pendingDeleteAtMs = now,
                            localRevision = clip.localRevision + 1L,
                        ),
                    )
                    add(id)
                }
            }
        }
    }

    suspend fun cancelPendingDeleteMany(ids: Set<String>): Int = withContext(Dispatchers.IO) {
        if (ids.isEmpty()) return@withContext 0
        database.withTransaction {
            var restored = 0
            for (id in ids) {
                val clip = clipDao.getById(id) ?: continue
                if (clip.deletedAtMs != null || clip.pendingDeleteAtMs == null) continue
                clipDao.upsert(
                    clip.copy(
                        pendingDeleteAtMs = null,
                        localRevision = clip.localRevision + 1L,
                    ),
                )
                restored += 1
            }
            restored
        }
    }

    suspend fun commitPendingDeleteMany(ids: Set<String>): Boolean = withContext(Dispatchers.IO) {
        if (ids.isEmpty()) return@withContext false
        val activeAccount = activeAccountProvider()
        val (anySyncedDelete, filesToDelete) = database.withTransaction {
            val now = System.currentTimeMillis()
            var syncedDelete = false
            val candidateImages = linkedSetOf<String>()
            val candidateTexts = linkedSetOf<String>()
            for (id in ids) {
                val clip = clipDao.getById(id) ?: continue
                if (clip.pendingDeleteAtMs == null || clip.deletedAtMs != null) continue
                if (finalizeDeleteUnlocked(clip, activeAccount, now, candidateImages, candidateTexts)) {
                    syncedDelete = true
                }
            }
            syncedDelete to collectUnreferencedFiles(candidateImages, candidateTexts)
        }
        deleteFiles(filesToDelete)
        anySyncedDelete
    }

    suspend fun commitAllPendingDeletes(): Boolean = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        val (anySyncedDelete, filesToDelete) = database.withTransaction {
            val pending = clipDao.getPendingDeletes()
            var syncedDelete = false
            val now = System.currentTimeMillis()
            val candidateImages = linkedSetOf<String>()
            val candidateTexts = linkedSetOf<String>()
            for (clip in pending) {
                if (finalizeDeleteUnlocked(clip, activeAccount, now, candidateImages, candidateTexts)) {
                    syncedDelete = true
                }
            }
            syncedDelete to collectUnreferencedFiles(candidateImages, candidateTexts)
        }
        deleteFiles(filesToDelete)
        anySyncedDelete
    }

    suspend fun clearAllHistory(clearAtMs: Long = System.currentTimeMillis()): Boolean = withContext(Dispatchers.IO) {
        val activeAccount = activeAccountProvider()
        val (anySyncedDelete, filesToDelete) = database.withTransaction {
            val allLive = clipDao.getAllNonDeletedClips()
            var syncedDelete = false
            val candidateImages = linkedSetOf<String>()
            val candidateTexts = linkedSetOf<String>()
            for (clip in allLive) {
                if (finalizeDeleteUnlocked(clip, activeAccount, clearAtMs, candidateImages, candidateTexts)) {
                    syncedDelete = true
                }
            }
            syncedDelete to collectUnreferencedFiles(candidateImages, candidateTexts)
        }
        saved.deleteAllFileClips()
        deleteFiles(filesToDelete)
        anySyncedDelete
    }

    private suspend fun finalizeDeleteUnlocked(
        clip: ClipEntity,
        activeAccount: String?,
        nowMs: Long,
        candidateImages: MutableSet<String>,
        candidateTexts: MutableSet<String>,
    ): Boolean {
        clip.imageFilename?.let(candidateImages::add)
        clip.textFilename?.let(candidateTexts::add)
        if (activeAccount != null && clip.syncAccountId == activeAccount) {
            val newestClock = maxOf(
                clip.timestampMs,
                clip.modifiedAtMs,
                clip.pinnedAtMs,
                clip.bookmarkedAtMs,
                clip.tagsAtMs,
            )
            val deletedAt = maxOf(nowMs, newestClock + 1L)
            // Keep fileDescriptorJson until the server accepts the tombstone so its blobs can be retired.
            clipDao.upsert(
                clip.copy(
                    textContent = null,
                    textFilename = null,
                    imageFilename = null,
                    imageSha256 = null,
                    sourceApp = null,
                    sourcePackage = null,
                    isPinned = false,
                    isBookmarked = false,
                    deletedAtMs = deletedAt,
                    pendingDeleteAtMs = null,
                    modifiedAtMs = deletedAt,
                    dirty = true,
                    localRevision = clip.localRevision + 1L,
                    remoteClipJson = null,
                ),
            )
            return true
        } else {
            clipDao.deleteById(clip.id)
            return false
        }
    }

    private suspend fun collectUnreferencedFiles(
        imageFilenames: Set<String>,
        textFilenames: Set<String>,
    ): List<File> = buildList {
        for (filename in imageFilenames) {
            if (clipDao.countImageFilenameReferences(filename, "") == 0) {
                add(imageFileFor(filename))
            }
        }
        for (filename in textFilenames) {
            if (clipDao.countTextFilenameReferences(filename, "") == 0) {
                add(textFileFor(filename))
            }
        }
    }

    private fun deleteFiles(files: List<File>) {
        for (file in files) {
            file.delete()
        }
    }

    suspend fun removeUnreferencedImageFile(filename: String, excludeClipId: String) {
        if (clipDao.countImageFilenameReferences(filename, excludeClipId) == 0) {
            imageFileFor(filename).delete()
        }
    }

    suspend fun removeUnreferencedTextFile(filename: String, excludeClipId: String) {
        if (clipDao.countTextFilenameReferences(filename, excludeClipId) == 0) {
            textFileFor(filename).delete()
        }
    }

    private fun hasTags(clip: ClipEntity): Boolean {
        val raw = clip.remoteClipJson ?: return false
        return try {
            val tags = json.parseToJsonElement(raw).jsonObject["tags"] as? JsonArray ?: return false
            tags.any { (it as? JsonPrimitive)?.contentOrNull?.isNotBlank() == true }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            Log.w(TAG, "Unable to read clip tags")
            throw UnreadableClipTagsException()
        }
    }

    private fun isProtected(clip: ClipEntity): Boolean =
        clip.isPinned || clip.isBookmarked || hasTags(clip)

    private suspend fun unprotectedLiveClipsNewestFirst(): List<ClipEntity> =
        clipDao.getUnprotectedLiveClipsNewestFirst().filterNot(::isProtected)

    suspend fun countClipsOlderThan(retention: RetentionPeriod): Int = withContext(Dispatchers.IO) {
        if (retention.days <= 0) return@withContext 0
        val cutoffMs = System.currentTimeMillis() - retention.days.toLong() * MILLIS_PER_DAY
        clipDao.getClipsOlderThan(cutoffMs).count { !isProtected(it) } + saved.countFileClipsOlderThan(cutoffMs)
    }

    suspend fun pruneHistory(retention: RetentionPeriod): Boolean = withContext(Dispatchers.IO) {
        val filesToDelete = try {
            database.withTransaction {
                val candidateImages = linkedSetOf<String>()
                val candidateTexts = linkedSetOf<String>()
                if (retention.days > 0) {
                    val cutoffMs = System.currentTimeMillis() - retention.days.toLong() * MILLIS_PER_DAY
                    val expired = clipDao.getClipsOlderThan(cutoffMs).filterNot(::isProtected)
                    for (clip in expired) {
                        clip.imageFilename?.let(candidateImages::add)
                        clip.textFilename?.let(candidateTexts::add)
                        clipDao.deleteById(clip.id)
                    }
                }
                for (clip in unprotectedLiveClipsNewestFirst().drop(CLIP_CEILING)) {
                    clip.imageFilename?.let(candidateImages::add)
                    clip.textFilename?.let(candidateTexts::add)
                    clipDao.deleteById(clip.id)
                }
                collectUnreferencedFiles(candidateImages, candidateTexts)
            }
        } catch (_: UnreadableClipTagsException) {
            return@withContext false
        }
        if (retention.days > 0) {
            saved.pruneFileClips(System.currentTimeMillis() - retention.days.toLong() * MILLIS_PER_DAY)
        }
        deleteFiles(filesToDelete)
        true
    }

    private class UnreadableClipTagsException : Exception("Clip tags could not be read")

    companion object {
        const val TYPE_TEXT = "text"
        const val TYPE_IMAGE = "image"
        const val INLINE_TEXT_LIMIT_BYTES = 50_000

        const val PREVIEW_TEXT_LENGTH = 500

        /** The most clips kept whatever "Keep clips for" says; Saved clips do not count. */
        const val CLIP_CEILING = 10_000
        private const val TAG = "YankClipRepository"
        private const val CLIPS_DIR_NAME = "clips"
        private const val STAGING_DIR_NAME = "sync_staging"
        private const val MILLIS_PER_DAY = 86_400_000L
        private const val MAX_TITLE_LENGTH = 120
        private const val OCTET_STREAM = "application/octet-stream"
        private const val TEXT_PLAIN = "text/plain"
        private const val MAX_COLOR_TEXT_LENGTH = 48

        private val HEX_COLOR_REGEX = Regex("^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$")
        private val RGB_COLOR_REGEX = Regex(
            "^rgba?\\(\\s*(\\d{1,3})\\s*,\\s*(\\d{1,3})\\s*,\\s*(\\d{1,3})(?:\\s*,\\s*[0-9.]+)?\\s*\\)$",
            RegexOption.IGNORE_CASE,
        )
        private val CODE_SIGNALS = listOf(
            "func ", "function ", "const ", "let ", "var ", "def ", "class ", "import ",
            "#include", "=>", "</", "println", "console.", "public ", "private ",
            "return ", "$ ", "sudo ", "npm ", "git ", "curl ", "val ", "fun ", "adb ",
        )

        fun classify(clip: ClipEntity): ClipClassification {
            if (clip.type == TYPE_IMAGE) return ClipClassification(ClipKind.IMAGE, null)
            val text = clip.textContent.orEmpty()
            val swatch = parseColorInt(text)
            if (swatch != null) return ClipClassification(ClipKind.COLOR, swatch)
            if (isLink(text)) return ClipClassification(ClipKind.LINK, null)
            if (looksLikeCode(text)) return ClipClassification(ClipKind.CODE, null)
            return ClipClassification(ClipKind.TEXT, null)
        }

        fun displayTitle(clip: ClipEntity): String {
            if (clip.type == TYPE_IMAGE) {
                val explicit = clip.textContent?.trim().orEmpty()
                if (explicit.isNotEmpty()) return firstLine(explicit)
                return clip.sourceApp?.let { "Image from $it" } ?: "Image"
            }
            val value = clip.textContent?.trim().orEmpty()
            if (value.isEmpty()) return "Empty clip"
            return firstLine(value)
        }

        fun compactAge(timestampMs: Long, nowMs: Long = System.currentTimeMillis()): String {
            val seconds = ((nowMs - timestampMs) / 1000L).coerceAtLeast(0L)
            return when {
                seconds < 60L -> "now"
                seconds < 3600L -> "${seconds / 60L}m"
                seconds < 86_400L -> "${seconds / 3600L}h"
                seconds < 604_800L -> "${seconds / 86_400L}d"
                else -> "${seconds / 604_800L}w"
            }
        }

        /** Row meta from the boards: "MacBook Pro · 5m" for a clip from another device, "2m" for this one. */
        fun metaFor(clip: ClipEntity, thisDeviceName: String, nowMs: Long = System.currentTimeMillis()): String {
            val age = compactAge(clip.timestampMs, nowMs)
            val origin = clip.deviceOrigin.takeIf { it.isNotBlank() && it != thisDeviceName }
            return if (origin != null) "$origin · $age" else age
        }

        fun timeGroupFor(clip: ClipEntity, zone: ZoneId = ZoneId.systemDefault()): ClipTimeGroup {
            val today = LocalDate.now(zone)
            val clipDate = Instant.ofEpochMilli(clip.timestampMs).atZone(zone).toLocalDate()
            return when {
                !clipDate.isBefore(today) -> ClipTimeGroup.TODAY
                !clipDate.isBefore(today.minusDays(1)) -> ClipTimeGroup.YESTERDAY
                else -> ClipTimeGroup.EARLIER
            }
        }

        fun detectImageMime(bytes: ByteArray): Pair<String, String> {
            return when {
                bytes.size >= 8 && bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() &&
                    bytes[2] == 0x4e.toByte() && bytes[3] == 0x47.toByte() -> "image/png" to "png"
                bytes.size >= 3 && bytes[0] == 0xff.toByte() && bytes[1] == 0xd8.toByte() &&
                    bytes[2] == 0xff.toByte() -> "image/jpeg" to "jpg"
                bytes.size >= 12 && bytes[0] == 0x52.toByte() && bytes[1] == 0x49.toByte() &&
                    bytes[2] == 0x46.toByte() && bytes[3] == 0x46.toByte() &&
                    bytes[8] == 0x57.toByte() && bytes[9] == 0x45.toByte() &&
                    bytes[10] == 0x42.toByte() && bytes[11] == 0x50.toByte() -> "image/webp" to "webp"
                bytes.size >= 6 && bytes[0] == 0x47.toByte() && bytes[1] == 0x49.toByte() &&
                    bytes[2] == 0x46.toByte() -> "image/gif" to "gif"
                else -> "image/png" to "png"
            }
        }

        fun detectImageExtension(bytes: ByteArray): String = detectImageMime(bytes).second

        private val json = Json { ignoreUnknownKeys = true }

        private fun stripRichAndTruncationFields(rawJson: String): String? {
            return try {
                val map = json.parseToJsonElement(rawJson).jsonObject.toMutableMap()
                map["hasRichFile"] = JsonPrimitive(false)
                map["hasRichContent"] = JsonPrimitive(false)
                map["isTruncated"] = JsonPrimitive(false)
                map.remove("originalSizeBytes")
                map.remove("searchIndex")
                SyncEngine.canonicalJson(JsonObject(map))
            } catch (error: Exception) {
                Log.w(TAG, "Ignoring malformed remoteClipJson on edit: ${error.message}")
                null
            }
        }

        private fun firstLine(text: String): String {
            val line = text.lineSequence().firstOrNull { it.isNotBlank() }?.trim() ?: text.trim()
            return if (line.length > MAX_TITLE_LENGTH) line.take(MAX_TITLE_LENGTH - 1) + "…" else line
        }

        private fun parseColorInt(text: String): Int? {
            val trimmed = text.trim()
            if (trimmed.isEmpty() || trimmed.length > MAX_COLOR_TEXT_LENGTH || trimmed.contains('\n')) return null
            if (HEX_COLOR_REGEX.matches(trimmed)) {
                val hex = trimmed.substring(1)
                return when (hex.length) {
                    3 -> {
                        val r = "${hex[0]}${hex[0]}".toInt(16)
                        val g = "${hex[1]}${hex[1]}".toInt(16)
                        val b = "${hex[2]}${hex[2]}".toInt(16)
                        (0xFF shl 24) or (r shl 16) or (g shl 8) or b
                    }
                    6 -> (0xFF shl 24) or hex.toInt(16)
                    8 -> {
                        val r = hex.substring(0, 2).toInt(16)
                        val g = hex.substring(2, 4).toInt(16)
                        val b = hex.substring(4, 6).toInt(16)
                        val a = hex.substring(6, 8).toInt(16)
                        (a shl 24) or (r shl 16) or (g shl 8) or b
                    }
                    else -> null
                }
            }
            val rgbMatch = RGB_COLOR_REGEX.matchEntire(trimmed)
            if (rgbMatch != null) {
                val r = rgbMatch.groupValues[1].toInt().coerceIn(0, 255)
                val g = rgbMatch.groupValues[2].toInt().coerceIn(0, 255)
                val b = rgbMatch.groupValues[3].toInt().coerceIn(0, 255)
                return (0xFF shl 24) or (r shl 16) or (g shl 8) or b
            }
            return null
        }

        private fun isLink(text: String): Boolean {
            val trimmed = text.trim()
            if (trimmed.isEmpty() || trimmed.any { it.isWhitespace() }) return false
            return try {
                val uri = URI(trimmed)
                (uri.scheme == "http" || uri.scheme == "https") && !uri.host.isNullOrBlank()
            } catch (_: URISyntaxException) {
                false
            }
        }

        private fun looksLikeCode(text: String): Boolean {
            if (text.contains('{') && text.contains('}')) return true
            if (text.contains("```")) return true
            if (CODE_SIGNALS.any { text.contains(it) }) return true
            val lines = text.lines()
            val indented = lines.count { it.startsWith("  ") || it.startsWith("\t") }
            return lines.size >= 3 && indented >= 2
        }
    }
}
