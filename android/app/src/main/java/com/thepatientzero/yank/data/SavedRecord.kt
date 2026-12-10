// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CodingErrorAction
import java.util.UUID

/** A speaker a meeting transcript labels, such as `S1`. */
data class SavedSpeaker(val id: String, val name: String)

/** One action item of a meeting. [due] is milliseconds since 1970. */
data class SavedTodo(val id: String, val text: String, val done: Boolean, val owner: String? = null, val due: Long? = null) {
    companion object {
        private const val ID_LENGTH = 12

        /** A to-do id is 8 to 32 characters. This one is 12 random hex digits, the same rule every client uses. */
        fun newId(): String = UUID.randomUUID().toString().replace("-", "").take(ID_LENGTH)
    }
}

/**
 * One Saved item that is a note, a page, a meeting or a file; text and link items stay snippets and quicklinks. The shape is
 * `docs/SYNC-ITEMS.md`, "Saved items". The item is kept as the JSON object the record carries, so a field or a kind this
 * build does not know survives a merge unchanged. Every field is an object `{"value", "changedAt"}`; `kind`, `createdAt` and
 * the origin keys have no clock.
 */
class SavedRecord private constructor(val id: String, val item: JsonObject) {
    val kind: String get() = attribute(KIND).orEmpty()
    val createdAtMs: Long get() = longAttribute(CREATED_AT) ?: 0L

    /** True for a kind this build shows. Any other kind is kept and shown nowhere. */
    val isKnownKind: Boolean get() = kind in KINDS

    val name: String get() = string(NAME).orEmpty()
    val keyword: String? get() = string(KEYWORD)
    val group: String? get() = string(GROUP)?.ifBlank { null }
    val isDeleted: Boolean get() = bool(DELETED) ?: false
    val deviceOrigin: String? get() = attribute("deviceOrigin")
    val deviceName: String? get() = attribute("deviceName")

    // Note
    val text: String get() = string(TEXT).orEmpty()
    val isRenamed: Boolean get() = bool(RENAMED) ?: false

    // Page
    val address: String? get() = string(ADDRESS)
    val title: String get() = string(TITLE).orEmpty()
    val readIndex: Int get() = (long(READ_INDEX) ?: 0L).coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
    val hasText: Boolean get() = bool(HAS_TEXT) ?: false

    // Meeting
    val startedAtMs: Long? get() = long(STARTED_AT)
    val endedAtMs: Long? get() = long(ENDED_AT)
    val speakers: List<SavedSpeaker> get() = array(SPEAKERS).mapNotNull { entry ->
        val obj = entry as? JsonObject ?: return@mapNotNull null
        SavedSpeaker(obj.str("id") ?: return@mapNotNull null, obj.str("name").orEmpty())
    }
    val summary: String get() = string(SUMMARY).orEmpty()
    val decisions: List<String> get() = array(DECISIONS).mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
    val todos: List<SavedTodo> get() = array(TODOS).mapNotNull { entry ->
        val obj = entry as? JsonObject ?: return@mapNotNull null
        SavedTodo(
            id = obj.str("id") ?: return@mapNotNull null,
            text = obj.str("text").orEmpty(),
            done = (obj["done"] as? JsonPrimitive)?.booleanOrNull ?: false,
            owner = obj.str("owner"),
            due = (obj["due"] as? JsonPrimitive)?.longOrNull?.let { if (it < SECONDS_LIMIT) it * MILLIS_PER_SECOND else it },
        )
    }
    val hasTranscript: Boolean get() = bool(HAS_TRANSCRIPT) ?: false
    val hasAudio: Boolean get() = bool(HAS_AUDIO) ?: false

    // File
    val fileName: String? get() = attribute("fileName")
    val mimeType: String? get() = attribute("type")
    val size: Long? get() = longAttribute("size")
    val sha256: String? get() = attribute("sha256")
    val origin: String? get() = attribute("origin")

    val durationMs: Long? get() = longAttribute(DURATION_MS)
    val audioMime: String? get() = attribute(MIME)
    val voiceTranscript: String? get() = string(VOICE_TRANSCRIPT)?.ifBlank { null }

    val openedAtMs: Long? get() = long(OPENED_AT)
    val dismissedAtMs: Long? get() = long(DISMISSED_AT)

    /** A Saved file stays. A file clip is deleted by "Keep clips for". */
    val isKept: Boolean get() = bool(KEPT) ?: false

    /** The files this record carries now, by the name the envelope gives them. A deleted record names none. */
    val fileNames: Set<String>
        get() {
            if (isDeleted) return emptySet()
            return when (kind) {
                KIND_PAGE -> if (hasText) setOf(FILE_TEXT) else emptySet()
                KIND_MEETING -> buildSet {
                    if (hasTranscript) add(FILE_TRANSCRIPT)
                    if (hasAudio) add(FILE_CONTENT)
                }
                KIND_FILE, KIND_VOICE -> setOf(FILE_CONTENT)
                else -> emptySet()
            }
        }

    /** When the record last changed anywhere. */
    val newestChangeMs: Long
        get() = item.values.mapNotNull { clockOf(it) }.fold(createdAtMs, ::maxOf)

    /** The page, meeting or file title to show in a list. */
    val displayName: String
        get() = name.ifBlank {
            when (kind) {
                KIND_PAGE -> title.ifBlank { address.orEmpty() }
                KIND_FILE -> fileName.orEmpty()
                else -> ""
            }
        }

    // Changes

    /** Sets one field. The change time is [nowMs], or one millisecond after the field's last change when that is later. */
    fun with(key: String, value: JsonElement, nowMs: Long): SavedRecord {
        if (isDeleted) return this
        val current = fieldObject(key)
        if (current != null && current[VALUE] == value) return this
        val stamp = maxOf(nowMs, (clockOf(current) ?: 0L) + 1L)
        return SavedRecord(id, JsonObject(item + (key to field(value, stamp, current))))
    }

    fun withName(name: String, nowMs: Long): SavedRecord {
        val named = with(NAME, JsonPrimitive(name), nowMs)
        return if (kind == KIND_NOTE) named.with(RENAMED, JsonPrimitive(true), nowMs) else named
    }

    /** Changes a note's text. While the person has not named the note, its name follows the first line. */
    fun withText(text: String, nowMs: Long): SavedRecord {
        val changed = with(TEXT, JsonPrimitive(text), nowMs)
        return if (isRenamed) changed else changed.with(NAME, JsonPrimitive(derivedName(text)), nowMs)
    }

    fun withKeyword(keyword: String?, nowMs: Long): SavedRecord =
        with(KEYWORD, keyword?.let { JsonPrimitive(it) } ?: JsonNull, nowMs)

    fun withGroup(group: String?, nowMs: Long): SavedRecord =
        with(GROUP, group?.trim()?.ifEmpty { null }?.let { JsonPrimitive(it) } ?: JsonNull, nowMs)

    fun withReadIndex(index: Int, nowMs: Long): SavedRecord = with(READ_INDEX, JsonPrimitive(maxOf(index, 0)), nowMs)

    fun withoutAudio(nowMs: Long): SavedRecord = if (hasAudio) with(HAS_AUDIO, JsonPrimitive(false), nowMs) else this

    fun withOpened(nowMs: Long): SavedRecord = if (openedAtMs != null) this else with(OPENED_AT, JsonPrimitive(nowMs), nowMs)

    fun withDismissed(nowMs: Long): SavedRecord = if (dismissedAtMs != null) this else with(DISMISSED_AT, JsonPrimitive(nowMs), nowMs)

    fun withTranscript(text: String, nowMs: Long): SavedRecord =
        with(VOICE_TRANSCRIPT, JsonPrimitive(cutToBytes(text, MAX_VOICE_TRANSCRIPT_BYTES)), nowMs)

    /** Deleting keeps every change time and empties the values. A deleted record names no files. */
    fun deleted(nowMs: Long): SavedRecord {
        if (isDeleted) return this
        val stamp = maxOf(nowMs, newestChangeMs + 1L)
        val emptied = item.mapValues { (key, value) ->
            when {
                key == DELETED || !isField(value) -> value
                key == NAME -> field(JsonPrimitive(""), clockOf(value) ?: stamp)
                else -> field(JsonNull, clockOf(value) ?: stamp)
            }
        }
        return SavedRecord(id, JsonObject(emptied + (DELETED to field(JsonPrimitive(true), stamp))))
    }

    /** Undo for a delete: puts back the fields [original] had and starts a new generation. */
    fun restoredFrom(original: SavedRecord, nowMs: Long): SavedRecord {
        val stamp = maxOf(nowMs, newestChangeMs + 1L)
        val fields = original.item.filterValues { isField(it) }
        return SavedRecord(id, JsonObject(item + fields + (DELETED to field(JsonPrimitive(false), stamp))))
    }

    // Reading

    private fun fieldObject(key: String): JsonObject? = (item[key] as? JsonObject)?.takeIf { isField(it) }

    private fun fieldValue(key: String): JsonElement? = fieldObject(key)?.get(VALUE)?.takeIf { it !is JsonNull }

    private fun string(key: String): String? = (fieldValue(key) as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun bool(key: String): Boolean? = (fieldValue(key) as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull

    private fun long(key: String): Long? = (fieldValue(key) as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull

    private fun array(key: String): List<JsonElement> = (fieldValue(key) as? JsonArray).orEmpty()

    private fun attribute(key: String): String? = (item[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun longAttribute(key: String): Long? = (item[key] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull

    private fun JsonObject.str(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

    override fun equals(other: Any?): Boolean = other is SavedRecord && other.id == id && other.item == item

    override fun hashCode(): Int = 31 * id.hashCode() + item.hashCode()

    companion object {
        /** A date below this is in seconds; every date in the sync format is milliseconds. */
        private const val SECONDS_LIMIT = 100_000_000_000L
        private const val MILLIS_PER_SECOND = 1_000L

        const val KIND = "kind"
        const val CREATED_AT = "createdAt"
        const val NAME = "name"
        const val KEYWORD = "keyword"
        const val GROUP = "group"
        const val DELETED = "deleted"
        const val TEXT = "text"
        const val RENAMED = "renamed"
        const val ADDRESS = "address"
        const val TITLE = "title"
        const val READ_INDEX = "readIndex"
        const val HAS_TEXT = "hasText"
        const val STARTED_AT = "startedAt"
        const val ENDED_AT = "endedAt"
        const val SPEAKERS = "speakers"
        const val SUMMARY = "summary"
        const val DECISIONS = "decisions"
        const val TODOS = "todos"
        const val HAS_TRANSCRIPT = "hasTranscript"
        const val HAS_AUDIO = "hasAudio"
        const val KEPT = "kept"
        const val OPENED_AT = "openedAt"
        const val DISMISSED_AT = "dismissedAt"
        const val VOICE_TRANSCRIPT = "transcript"
        const val DURATION_MS = "durationMs"
        const val MIME = "mime"

        const val KIND_NOTE = "note"
        const val KIND_PAGE = "page"
        const val KIND_MEETING = "meeting"
        const val KIND_FILE = "file"
        const val KIND_VOICE = "voice"
        val KINDS = setOf(KIND_NOTE, KIND_PAGE, KIND_MEETING, KIND_FILE, KIND_VOICE)

        const val FILE_TEXT = "text"
        const val FILE_TRANSCRIPT = "transcript"
        const val FILE_CONTENT = "content"

        const val ORIGIN_SHELF = "shelf"
        const val ORIGIN_COPY = "copy"
        const val ORIGIN_SHARE = "share"
        const val ORIGIN_SAVE = "save"

        const val MAX_NOTE_BYTES = 64 * 1024
        const val MAX_SUMMARY_BYTES = 64 * 1024
        const val MAX_PAGE_TEXT_BYTES = 2 * 1024 * 1024
        const val MAX_TRANSCRIPT_BYTES = 8 * 1024 * 1024
        const val MAX_VOICE_TRANSCRIPT_BYTES = 256 * 1024
        const val MAX_ADDRESS_CHARACTERS = 2048

        /** True for an address that opens a web page: http or https, and nothing else. */
        fun isWebAddress(address: String): Boolean {
            val scheme = runCatching { java.net.URI(address.trim()).scheme }.getOrNull()?.lowercase()
            return scheme == "http" || scheme == "https"
        }
        const val MAX_TITLE_CHARACTERS = 256
        const val MAX_NAME_CHARACTERS = 80
        const val MAX_FILE_NAME_CHARACTERS = 255
        private const val MAX_DEVICE_NAME_BYTES = 64
        private const val MAX_SPEAKERS = 16
        private const val MAX_DECISIONS = 200
        private const val MAX_DECISION_CHARACTERS = 1024
        private const val MAX_TODOS = 200
        private const val MAX_TODO_CHARACTERS = 1024
        private const val DEFAULT_NOTE_NAME = "Note"
        private const val VALUE = "value"
        private const val CHANGED_AT = "changedAt"
        private const val OCTET_STREAM = "application/octet-stream"

        /** Rebuilds a record from the `saved` object of an envelope. Null when it has no kind or creation time. */
        fun fromItem(id: String, item: JsonObject): SavedRecord? {
            val kind = (item[KIND] as? JsonPrimitive)?.takeIf { it.isString }?.content
            val created = (item[CREATED_AT] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
            if (kind.isNullOrEmpty() || created == null) return null
            return SavedRecord(id, item)
        }

        private fun isField(element: JsonElement): Boolean =
            element is JsonObject && clockOf(element) != null && element.containsKey(VALUE)

        private fun clockOf(element: JsonElement?): Long? =
            ((element as? JsonObject)?.get(CHANGED_AT) as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull

        private fun field(value: JsonElement, changedAtMs: Long, previous: JsonObject? = null) =
            JsonObject((previous ?: emptyMap()) + mapOf(VALUE to value, CHANGED_AT to JsonPrimitive(changedAtMs)))

        /** The first non-empty line, cut to the name limit. A note with no text is called "Note". */
        fun derivedName(text: String): String {
            val line = text.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() } ?: return DEFAULT_NOTE_NAME
            return line.takeCharacters(MAX_NAME_CHARACTERS)
        }

        /** [text] cut to at most [maxBytes] of UTF-8, never in the middle of a character. */
        fun cutToBytes(text: String, maxBytes: Int): String {
            val input = CharBuffer.wrap(text)
            Charsets.UTF_8.newEncoder().onMalformedInput(CodingErrorAction.REPLACE).encode(input, ByteBuffer.allocate(maxBytes), true)
            return text.substring(0, input.position())
        }

        private fun start(
            kind: String,
            name: String,
            group: String?,
            keyword: String?,
            nowMs: Long,
            deviceOrigin: String?,
            deviceName: String?,
            attributes: Map<String, JsonElement> = emptyMap(),
        ): LinkedHashMap<String, JsonElement> {
            val item = linkedMapOf<String, JsonElement>(KIND to JsonPrimitive(kind), CREATED_AT to JsonPrimitive(nowMs))
            deviceOrigin?.let { item["deviceOrigin"] = JsonPrimitive(it) }
            deviceName?.let { item["deviceName"] = JsonPrimitive(cutToBytes(it, MAX_DEVICE_NAME_BYTES)) }
            item.putAll(attributes)
            item[NAME] = field(JsonPrimitive(name), nowMs)
            item[KEYWORD] = field(keyword?.let { JsonPrimitive(it) } ?: JsonNull, nowMs)
            item[GROUP] = field(group?.trim()?.ifEmpty { null }?.let { JsonPrimitive(it) } ?: JsonNull, nowMs)
            item[DELETED] = field(JsonPrimitive(false), nowMs)
            return item
        }

        fun note(
            id: String,
            text: String,
            nowMs: Long,
            name: String? = null,
            group: String? = null,
            keyword: String? = null,
            deviceOrigin: String? = null,
            deviceName: String? = null,
        ): SavedRecord {
            val item = start(KIND_NOTE, name ?: derivedName(text), group, keyword, nowMs, deviceOrigin, deviceName)
            item[TEXT] = field(JsonPrimitive(text), nowMs)
            item[RENAMED] = field(JsonPrimitive(name != null), nowMs)
            return SavedRecord(id, JsonObject(item))
        }

        fun page(
            id: String,
            address: String,
            title: String,
            hasText: Boolean,
            nowMs: Long,
            group: String? = null,
            keyword: String? = null,
            deviceOrigin: String? = null,
            deviceName: String? = null,
        ): SavedRecord {
            val shownTitle = title.takeCharacters(MAX_TITLE_CHARACTERS)
            val item = start(
                KIND_PAGE, shownTitle.ifEmpty { address }.takeCharacters(MAX_NAME_CHARACTERS), group, keyword, nowMs, deviceOrigin, deviceName,
            )
            item[ADDRESS] = field(JsonPrimitive(address), nowMs)
            item[TITLE] = field(JsonPrimitive(shownTitle), nowMs)
            item[READ_INDEX] = field(JsonPrimitive(0), nowMs)
            item[HAS_TEXT] = field(JsonPrimitive(hasText), nowMs)
            return SavedRecord(id, JsonObject(item))
        }

        fun meeting(
            id: String,
            name: String,
            startedAtMs: Long,
            nowMs: Long,
            group: String? = null,
            deviceOrigin: String? = null,
            deviceName: String? = null,
        ): SavedRecord {
            val item = start(KIND_MEETING, name, group, null, nowMs, deviceOrigin, deviceName)
            item[STARTED_AT] = field(JsonPrimitive(startedAtMs), nowMs)
            item[ENDED_AT] = field(JsonNull, nowMs)
            item[SPEAKERS] = field(JsonArray(emptyList()), nowMs)
            item[SUMMARY] = field(JsonPrimitive(""), nowMs)
            item[DECISIONS] = field(JsonArray(emptyList()), nowMs)
            item[TODOS] = field(JsonArray(emptyList()), nowMs)
            item[HAS_TRANSCRIPT] = field(JsonPrimitive(false), nowMs)
            return SavedRecord(id, JsonObject(item))
        }

        /** [sha256] is 64 lowercase hex digits of the file. [kept] is true for a Saved file and false for a file clip. */
        fun file(
            id: String,
            fileName: String,
            mimeType: String,
            size: Long,
            sha256: String,
            origin: String,
            kept: Boolean,
            nowMs: Long,
            group: String? = null,
            deviceOrigin: String? = null,
            deviceName: String? = null,
        ): SavedRecord {
            val shownName = fileName.takeCharacters(MAX_FILE_NAME_CHARACTERS)
            val item = start(
                KIND_FILE, shownName, group, null, nowMs, deviceOrigin, deviceName,
                attributes = mapOf(
                    "fileName" to JsonPrimitive(shownName),
                    "type" to JsonPrimitive(mimeType.ifEmpty { OCTET_STREAM }),
                    "size" to JsonPrimitive(size),
                    "sha256" to JsonPrimitive(sha256),
                    "origin" to JsonPrimitive(origin),
                ),
            )
            item[KEPT] = field(JsonPrimitive(kept), nowMs)
            return SavedRecord(id, JsonObject(item))
        }

        fun voice(
            id: String,
            name: String,
            durationMs: Long,
            mimeType: String,
            nowMs: Long,
            group: String? = null,
            deviceOrigin: String? = null,
            deviceName: String? = null,
        ): SavedRecord {
            val item = start(
                KIND_VOICE, name.takeCharacters(MAX_NAME_CHARACTERS), group, null, nowMs, deviceOrigin, deviceName,
                attributes = mapOf(DURATION_MS to JsonPrimitive(durationMs), MIME to JsonPrimitive(mimeType)),
            )
            return SavedRecord(id, JsonObject(item))
        }

        fun speakersJson(speakers: List<SavedSpeaker>): JsonArray = JsonArray(
            speakers.take(MAX_SPEAKERS).map { JsonObject(mapOf("id" to JsonPrimitive(it.id), "name" to JsonPrimitive(it.name))) },
        )

        fun decisionsJson(decisions: List<String>): JsonArray =
            JsonArray(decisions.take(MAX_DECISIONS).map { JsonPrimitive(it.takeCharacters(MAX_DECISION_CHARACTERS)) })

        fun todosJson(todos: List<SavedTodo>): JsonArray = JsonArray(
            todos.take(MAX_TODOS).map { todo ->
                val fields = linkedMapOf<String, JsonElement>(
                    "id" to JsonPrimitive(todo.id),
                    "text" to JsonPrimitive(todo.text.takeCharacters(MAX_TODO_CHARACTERS)),
                    "done" to JsonPrimitive(todo.done),
                )
                todo.owner?.let { fields["owner"] = JsonPrimitive(it) }
                todo.due?.let { fields["due"] = JsonPrimitive(it) }
                JsonObject(fields)
            },
        )

        /**
         * The record two devices agree on. A delete or an undo starts a new generation, and fields merge only within one
         * generation: the larger change time wins, and an equal time takes the larger JSON text.
         */
        fun reconcile(a: SavedRecord, b: SavedRecord): SavedRecord {
            val aDeleted = a.deletedField()
            val bDeleted = b.deletedField()
            val aWins = fieldWins(aDeleted, bDeleted)
            val base = if (aWins) a else b
            val merged = LinkedHashMap(base.item)
            merged[CREATED_AT] = JsonPrimitive(minOf(a.createdAtMs, b.createdAtMs))
            if (aDeleted == bDeleted) {
                val keys = LinkedHashSet<String>().apply { addAll(a.item.keys); addAll(b.item.keys) }
                for (key in keys) {
                    val left = a.item[key]
                    val right = b.item[key]
                    when {
                        left == null -> if (right != null) merged[key] = right
                        right == null -> merged[key] = left
                        left is JsonObject && right is JsonObject && isField(left) && isField(right) ->
                            merged[key] = if (fieldWins(left, right)) left else right
                        isField(left) || isField(right) -> Unit
                        else -> merged[key] = if (precedes(left, right)) right else left
                    }
                }
            } else {
                // Another generation: only the keys that have no clock merge, and the larger value wins.
                for (key in b.item.keys + a.item.keys) {
                    val left = a.item[key]
                    val right = b.item[key]
                    if (left == null || right == null || isField(left) || isField(right) || key == KIND || key == CREATED_AT) continue
                    merged[key] = if (precedes(left, right)) right else left
                }
            }
            return SavedRecord(a.id, JsonObject(merged))
        }

        private fun SavedRecord.deletedField(): JsonObject =
            fieldObject(DELETED) ?: field(JsonPrimitive(false), createdAtMs)

        /** True when [a] beats [b]: the larger change time, and on an equal time the larger JSON text. */
        private fun fieldWins(a: JsonObject, b: JsonObject): Boolean {
            val aClock = clockOf(a) ?: 0L
            val bClock = clockOf(b) ?: 0L
            if (aClock != bClock) return aClock > bClock
            return !precedes(a[VALUE] ?: JsonNull, b[VALUE] ?: JsonNull)
        }

        /** Orders two values by their UTF-8 text with sorted keys and no spaces. */
        private fun precedes(a: JsonElement, b: JsonElement): Boolean =
            SyncEngine.utf8Greater(SyncEngine.canonicalJson(b), SyncEngine.canonicalJson(a))
    }
}
