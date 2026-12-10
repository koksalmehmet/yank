// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.room.withTransaction
import com.thepatientzero.yank.speech.MeetingTranscript
import com.thepatientzero.yank.sync.SyncCrypto
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.Locale

/** What came of saving a file. */
sealed interface SaveFileResult {
    /** The file is a Saved item now. */
    data class Saved(val item: SavedItemEntity) : SaveFileResult

    /** A live record with the same content exists, so nothing changed. */
    data class AlreadySaved(val item: SavedItemEntity) : SaveFileResult

    data class Failed(val message: String) : SaveFileResult
}

/**
 * The notes, pages, meetings and files of Saved on this phone. Every change is written as a new field value with a later
 * change time and marks the record for the next sync. Text and link items stay with [ClipRepository].
 */
class SavedRepository(
    private val context: Context,
    private val database: YankDatabase,
    private val activeAccountProvider: () -> String?,
    private val stagingDirectory: () -> File,
    private val deviceName: String,
) {
    private val dao = database.savedItemDao()
    val files = SavedFileStore(context.filesDir)

    fun observeLive(): Flow<List<SavedItemEntity>> = dao.observeLive()

    fun observe(id: String): Flow<SavedItemEntity?> = dao.observeById(id)

    suspend fun get(id: String): SavedItemEntity? = withContext(Dispatchers.IO) { dao.getById(id) }

    private fun newId(): String = SyncCrypto.hexEncode(SyncCrypto.randomBytes(SyncCrypto.ID_LENGTH))

    private suspend fun insert(record: SavedRecord): SavedItemEntity {
        val entity = SavedItemEntity.of(record, activeAccountProvider().orEmpty(), filesJson = null, syncPosition = 0L, dirty = true)
        dao.upsert(entity)
        return entity
    }

    /** Applies [change] to a live record and marks it for upload. Null when the record is gone. */
    private suspend fun change(id: String, change: (SavedRecord, Long) -> SavedRecord): SavedItemEntity? =
        withContext(Dispatchers.IO) { database.withTransaction { changeInTransaction(id, change) } }

    private suspend fun changeInTransaction(id: String, change: (SavedRecord, Long) -> SavedRecord): SavedItemEntity? {
        val current = dao.getById(id)?.takeIf { !it.deleted } ?: return null
        val record = current.record() ?: return null
        val next = change(record, System.currentTimeMillis())
        if (next == record) return current
        val entity = SavedItemEntity.of(next, current.syncAccountId, current.filesJson, current.syncPosition, dirty = true)
        dao.upsert(entity)
        return entity
    }

    // Notes

    /** Starts a note. Its name is its first line until the person names it. */
    suspend fun createNote(text: String, group: String? = null, id: String = newId()): SavedItemEntity? = withContext(Dispatchers.IO) {
        if (text.toByteArray(Charsets.UTF_8).size > SavedRecord.MAX_NOTE_BYTES) return@withContext null
        val now = System.currentTimeMillis()
        val record = SavedRecord.note(id, text, now, group = group, deviceOrigin = null, deviceName = deviceName)
        database.withTransaction { insert(record) }
    }

    /** Changes a note's text. Null when the text is too long or the note is gone. */
    suspend fun updateNoteText(id: String, text: String): SavedItemEntity? {
        if (text.toByteArray(Charsets.UTF_8).size > SavedRecord.MAX_NOTE_BYTES) return null
        return change(id) { record, now -> record.withText(text, now) }
    }

    // Every kind

    suspend fun rename(id: String, name: String): SavedItemEntity? =
        change(id) { record, now -> record.withName(name.trim().takeCharacters(SavedRecord.MAX_NAME_CHARACTERS), now) }

    suspend fun setGroup(id: String, group: String?): SavedItemEntity? = change(id) { record, now -> record.withGroup(group, now) }

    suspend fun setKeyword(id: String, keyword: String?): SavedItemEntity? =
        change(id) { record, now -> record.withKeyword(keyword, now) }

    /** Removes an item and its files. The record stays as a deletion until it has synced. Returns what it was. */
    suspend fun delete(id: String): SavedRecord? = withContext(Dispatchers.IO) {
        val was = database.withTransaction {
            val current = dao.getById(id)?.takeIf { !it.deleted } ?: return@withTransaction null
            val record = current.record() ?: return@withTransaction null
            val removed = record.deleted(System.currentTimeMillis())
            dao.upsert(SavedItemEntity.of(removed, current.syncAccountId, current.filesJson, current.syncPosition, dirty = true))
            record
        }
        if (was != null) files.deleteAll(id)
        was
    }

    /** Puts a removed item back, as a new generation of the record. */
    suspend fun restore(original: SavedRecord): SavedItemEntity? = withContext(Dispatchers.IO) {
        database.withTransaction {
            val current = dao.getById(original.id) ?: return@withTransaction null
            val record = current.record() ?: return@withTransaction null
            val restored = record.restoredFrom(original, System.currentTimeMillis())
            val entity = SavedItemEntity.of(restored, current.syncAccountId, current.filesJson, current.syncPosition, dirty = true)
            dao.upsert(entity)
            entity
        }
    }

    suspend fun markOpened(id: String): SavedItemEntity? = change(id) { record, now -> record.withOpened(now) }

    suspend fun dismiss(id: String): SavedItemEntity? = change(id) { record, now -> record.withDismissed(now) }

    // Pages

    /** The saved page with this address, if there is one. */
    suspend fun existingPage(address: String): SavedItemEntity? = withContext(Dispatchers.IO) { dao.findLivePage(address) }

    /** The saved note with exactly this text, if there is one. */
    suspend fun existingNote(text: String): SavedItemEntity? = withContext(Dispatchers.IO) {
        dao.getAllLive().firstOrNull { it.kind == SavedRecord.KIND_NOTE && it.record()?.text == text }
    }

    /**
     * Saves a page: its address, title and readable text. A page of the same address that is already saved is updated
     * instead of added again. Text over 2 MiB is not kept; the page keeps its address only.
     */
    suspend fun savePage(
        address: String,
        title: String,
        readableText: String?,
        group: String? = null,
        id: String = newId(),
    ): SavedItemEntity? =
        withContext(Dispatchers.IO) {
            if (address.characterCount() > SavedRecord.MAX_ADDRESS_CHARACTERS) return@withContext null
            val textBytes = readableText?.takeIf { it.isNotBlank() }?.toByteArray(Charsets.UTF_8)
                ?.takeIf { it.size <= SavedRecord.MAX_PAGE_TEXT_BYTES }
            database.withTransaction {
                val existing = dao.findLivePage(address)
                val saved = if (existing == null) {
                    val record = SavedRecord.page(
                        id = id,
                        address = address,
                        title = title,
                        hasText = textBytes != null,
                        nowMs = System.currentTimeMillis(),
                        group = group,
                        deviceName = deviceName,
                    )
                    insert(record)
                } else {
                    val textChanged = textBytes != null && !files.fileFor(existing.id, SavedRecord.FILE_TEXT).hasBytes(textBytes)
                    val changed = changeInTransaction(existing.id) { record, now ->
                        val titled = if (title.isBlank()) record else record.with(SavedRecord.TITLE, JsonPrimitive(title.takeCharacters(SavedRecord.MAX_TITLE_CHARACTERS)), now)
                        if (textBytes == null) {
                            titled
                        } else {
                            val withText = titled.with(SavedRecord.HAS_TEXT, JsonPrimitive(true), now)
                            // The sentence where read aloud stopped points into the old text.
                            if (textChanged) withText.withReadIndex(0, now) else withText
                        }
                    } ?: return@withTransaction null
                    // The record itself may read the same; the new text file still has to go out, so the record is marked for upload.
                    if (textChanged) changed.copy(dirty = true).also { dao.upsert(it) } else changed
                }
                if (textBytes != null) files.write(saved.id, SavedRecord.FILE_TEXT, textBytes)
                saved
            }
        }

    private fun File.hasBytes(bytes: ByteArray): Boolean = isFile && length() == bytes.size.toLong() && readBytes().contentEquals(bytes)

    suspend fun readPage(address: String, subject: String?): Boolean {
        val page = PageFetcher.fetch(address)?.takeIf { it.text.isNotBlank() } ?: return false
        return savePage(address, subject ?: page.title.ifBlank { address }, page.text) != null
    }

    /** The readable text of a page, or null when this phone does not hold it. */
    suspend fun pageText(id: String): String? = withContext(Dispatchers.IO) {
        val file = files.fileFor(id, SavedRecord.FILE_TEXT)
        if (file.isFile) file.readText(Charsets.UTF_8) else null
    }

    suspend fun textsFor(question: String, kinds: Set<String>, limit: Int): List<LibraryText> = withContext(Dispatchers.IO) {
        val wanted = question.lowercase(Locale.ROOT).split(NOT_A_WORD).filter { it.length >= MIN_QUESTION_WORD }.toSet()
        if (wanted.isEmpty()) return@withContext emptyList()
        dao.getAllLive()
            .filter { it.kind in kinds }
            .mapNotNull { item ->
                val text = textOf(item)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                val haystack = "${item.name} $text".lowercase(Locale.ROOT)
                val score = wanted.count { it in haystack }
                if (score == 0) null else score to LibraryText(item.id, item.name, text.take(MAX_TEXT_PER_ITEM))
            }
            .sortedByDescending { it.first }
            .take(limit)
            .map { it.second }
    }

    private fun textOf(item: SavedItemEntity): String? {
        val record = item.record() ?: return null
        return when (item.kind) {
            SavedRecord.KIND_NOTE -> record.text
            SavedRecord.KIND_VOICE -> record.voiceTranscript
            SavedRecord.KIND_PAGE -> files.fileFor(item.id, SavedRecord.FILE_TEXT).takeIf { it.isFile }?.readText(Charsets.UTF_8)
            SavedRecord.KIND_MEETING -> {
                val transcript = files.fileFor(item.id, SavedRecord.FILE_TRANSCRIPT).takeIf { it.isFile }
                    ?.readText(Charsets.UTF_8)?.let { MeetingTranscript.readable(it, record.speakers) }
                listOf(record.summary, record.decisions.joinToString("\n"), transcript.orEmpty()).filter { it.isNotBlank() }.joinToString("\n\n")
            }
            else -> null
        }
    }

    /** Remembers the sentence where read aloud stopped. */
    suspend fun setReadIndex(id: String, index: Int): SavedItemEntity? = change(id) { record, now -> record.withReadIndex(index, now) }

    // Meetings

    /**
     * Saves a recorded meeting: its name, when it ran, who spoke, the transcript and, when a provider wrote them, the notes. Null when the transcript is larger than a
     * record may carry. The audio is not part of it and stays on this phone.
     */
    suspend fun createMeeting(
        name: String,
        startedAtMs: Long,
        endedAtMs: Long,
        speakers: List<SavedSpeaker>,
        transcript: ByteArray,
        summary: String = "",
        decisions: List<String> = emptyList(),
        todos: List<SavedTodo> = emptyList(),
        audio: File? = null,
    ): SavedItemEntity? = withContext(Dispatchers.IO) {
        if (transcript.size > SavedRecord.MAX_TRANSCRIPT_BYTES) return@withContext null
        database.withTransaction {
            val now = System.currentTimeMillis()
            val record = SavedRecord.meeting(newId(), name, startedAtMs, now, deviceOrigin = null, deviceName = deviceName)
                .with(SavedRecord.ENDED_AT, JsonPrimitive(endedAtMs), now)
                .with(SavedRecord.SPEAKERS, SavedRecord.speakersJson(speakers), now)
                .with(SavedRecord.HAS_TRANSCRIPT, JsonPrimitive(true), now)
                .with(SavedRecord.SUMMARY, JsonPrimitive(SavedRecord.cutToBytes(summary, SavedRecord.MAX_SUMMARY_BYTES)), now)
                .with(SavedRecord.DECISIONS, SavedRecord.decisionsJson(decisions), now)
                .with(SavedRecord.TODOS, SavedRecord.todosJson(todos), now)
                .let { if (audio != null) it.with(SavedRecord.HAS_AUDIO, JsonPrimitive(true), now) else it }
            val saved = insert(record)
            files.write(saved.id, SavedRecord.FILE_TRANSCRIPT, transcript)
            audio?.let { files.receive(it, saved.id, SavedRecord.FILE_CONTENT) }
            saved
        }
    }

    suspend fun removeMeetingAudio(id: String): SavedItemEntity? {
        val changed = change(id) { record, now -> if (record.kind == SavedRecord.KIND_MEETING) record.withoutAudio(now) else record }
        withContext(Dispatchers.IO) { files.fileFor(id, SavedRecord.FILE_CONTENT).delete() }
        return changed
    }

    /** Ticks or unticks a to-do of a meeting. */
    suspend fun setTodoDone(id: String, todoId: String, done: Boolean): SavedItemEntity? = change(id) { record, now ->
        record.with(
            SavedRecord.TODOS,
            SavedRecord.todosJson(record.todos.map { if (it.id == todoId) it.copy(done = done) else it }),
            now,
        )
    }

    suspend fun createVoice(audio: File, durationMs: Long, mimeType: String, name: String, transcript: String?): SavedItemEntity =
        withContext(Dispatchers.IO) {
            database.withTransaction {
                val now = System.currentTimeMillis()
                val base = SavedRecord.voice(newId(), name, durationMs, mimeType, now, deviceName = deviceName)
                val record = transcript?.takeIf { it.isNotBlank() }?.let { base.withTranscript(it, now) } ?: base
                val saved = insert(record)
                files.receive(audio, record.id, SavedRecord.FILE_CONTENT)
                saved
            }
        }

    suspend fun setTranscript(id: String, text: String): SavedItemEntity? =
        change(id) { record, now -> if (record.kind == SavedRecord.KIND_VOICE) record.withTranscript(text, now) else record }

    // Files

    /**
     * Saves a file from [source]: copied here, hashed, and written as a `file` record. A live record with the same content
     * is returned unchanged. [kept] is true for a Saved file and false for a file clip.
     */
    suspend fun saveFile(source: Uri, origin: String, kept: Boolean, group: String? = null): SaveFileResult =
        saveStream(
            origin = origin,
            kept = kept,
            group = group,
            name = { displayNameOf(source) ?: DEFAULT_FILE_NAME },
            mimeType = { context.contentResolver.getType(source).orEmpty() },
            open = { context.contentResolver.openInputStream(source) },
        )

    suspend fun saveLocalFile(source: File, fileName: String, mimeType: String, origin: String, kept: Boolean): SaveFileResult =
        saveStream(
            origin = origin,
            kept = kept,
            group = null,
            name = { fileName },
            mimeType = { mimeType },
            open = { source.inputStream() },
        )

    private suspend fun saveStream(
        origin: String,
        kept: Boolean,
        group: String?,
        name: () -> String,
        mimeType: () -> String,
        open: () -> InputStream?,
    ): SaveFileResult = withContext(Dispatchers.IO) {
        val staged = File(stagingDirectory(), "saved_${newId()}.tmp")
        try {
            val fileName = name()
            val mime = mimeType()
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0L
            val input = open() ?: return@withContext SaveFileResult.Failed("Could not read the file.")
            input.use { stream ->
                FileOutputStream(staged).use { output ->
                    val buffer = ByteArray(COPY_BUFFER_BYTES)
                    while (true) {
                        val read = stream.read(buffer)
                        if (read < 0) break
                        size += read
                        if (size > MAX_FILE_BYTES) return@withContext SaveFileResult.Failed(TOO_LARGE_MESSAGE)
                        digest.update(buffer, 0, read)
                        output.write(buffer, 0, read)
                    }
                }
            }
            val sha = SyncCrypto.hexEncode(digest.digest())
            database.withTransaction {
                dao.findLiveFile(sha)?.let { return@withTransaction SaveFileResult.AlreadySaved(it) }
                val record = SavedRecord.file(
                    id = newId(),
                    fileName = fileName,
                    mimeType = mime,
                    size = size,
                    sha256 = sha,
                    origin = origin,
                    kept = kept,
                    nowMs = System.currentTimeMillis(),
                    group = group,
                    deviceName = deviceName,
                )
                val saved = insert(record)
                files.receive(staged, record.id, SavedRecord.FILE_CONTENT)
                SaveFileResult.Saved(saved)
            }
        } catch (error: IOException) {
            SaveFileResult.Failed("Could not read the file.")
        } catch (error: SecurityException) {
            // The app no longer holds the grant for this file.
            SaveFileResult.Failed("Could not read the file.")
        } finally {
            staged.delete()
        }
    }

    /** Makes a file clip a Saved file, so "Keep clips for" no longer deletes it. */
    suspend fun keepFile(id: String): SavedItemEntity? =
        change(id) { record, now -> record.with(SavedRecord.KEPT, JsonPrimitive(true), now) }

    private fun displayNameOf(uri: Uri): String? {
        val fromProvider = runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        }.getOrNull()
        return (fromProvider ?: uri.lastPathSegment)?.takeIf { it.isNotBlank() }?.substringAfterLast('/')
    }

    // Retention

    /** How many file clips "Keep clips for" would delete with this window. Saved files and shelf drops stay. */
    suspend fun countFileClipsOlderThan(cutoffMs: Long): Int = withContext(Dispatchers.IO) {
        dao.getFileClipsOlderThan(cutoffMs).count { expires(it) }
    }

    /** Deletes the file clips older than [cutoffMs]. Saved files and shelf drops stay. */
    suspend fun pruneFileClips(cutoffMs: Long) {
        withContext(Dispatchers.IO) {
            database.withTransaction {
                for (clip in dao.getFileClipsOlderThan(cutoffMs)) if (expires(clip)) remove(clip)
            }
        }
    }

    /** A file dropped on a computer's file shelf is exempt from "Keep clips for" on every device. */
    private fun expires(clip: SavedItemEntity): Boolean = clip.record()?.origin != SHELF_ORIGIN

    /** Deletes every file clip, as when the person clears the history. Saved files stay. */
    suspend fun deleteAllFileClips() {
        withContext(Dispatchers.IO) {
            database.withTransaction {
                for (clip in dao.getFileClipsOlderThan(Long.MAX_VALUE)) remove(clip)
            }
        }
    }

    private suspend fun remove(entity: SavedItemEntity) {
        val record = entity.record() ?: return
        val removed = record.deleted(System.currentTimeMillis())
        dao.upsert(SavedItemEntity.of(removed, entity.syncAccountId, entity.filesJson, entity.syncPosition, dirty = true))
        files.deleteAll(entity.id)
    }

    private companion object {
        /** The most one file may hold. The server takes 256 MiB sealed, and sealing adds a little to every chunk. */
        const val MAX_FILE_BYTES = 250L * 1024L * 1024L
        const val TOO_LARGE_MESSAGE = "This file is larger than 250 MB, the most Yank can keep."
        const val DEFAULT_FILE_NAME = "File"
        const val COPY_BUFFER_BYTES = 64 * 1024
        const val SHELF_ORIGIN = "shelf"
        const val MIN_QUESTION_WORD = 3
        const val MAX_TEXT_PER_ITEM = 8_000
        val NOT_A_WORD = Regex("[^\\p{L}\\p{N}]+")
    }
}
