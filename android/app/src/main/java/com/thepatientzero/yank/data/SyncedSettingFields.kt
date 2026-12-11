// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.SharedPreferences
import com.thepatientzero.yank.sync.SyncEngine
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

/** A name or word the speech engine should prefer, and spellings it tends to write for it. */
data class VocabularyEntry(val term: String, val soundsLike: List<String> = emptyList())

/** A word swap applied to dictated text: whole words, ignoring case in [from]. */
data class WordReplacement(val from: String, val to: String)

enum class WritingStyle(val wire: String) {
    FORMAL("formal"),
    CASUAL("casual"),
    CONCISE("concise"),
    VERBATIM("verbatim"),
    ;

    companion object {
        fun fromWire(value: String): WritingStyle? = entries.firstOrNull { it.wire == value }
    }
}

/** How dictated text reads in one app. [app] is a package name on Android. */
data class AppStyle(val platform: String, val app: String, val name: String, val style: WritingStyle)

/** The morning card: whether it shows, and the time of day in minutes in this phone's own time zone. */
data class DigestSetting(val enabled: Boolean, val minutes: Int) {
    companion object {
        const val DEFAULT_MINUTES = 480
        val DEFAULT = DigestSetting(enabled = true, minutes = DEFAULT_MINUTES)
    }
}

/**
 * The settings fields beyond "Keep clips for", as `docs/SYNC-ITEMS.md` describes them: each key holds a field object
 * `{"value", "changedAt"}` that merges by itself. The objects are kept as they came, so a key this build does not know
 * is carried on the settings record untouched (see the engine), and a value that is out of range is kept for the next
 * write but never read.
 */
class SyncedSettingFields(private val prefs: SharedPreferences) {
    /** The stored field object of [key], or null when it was never chosen or synced. */
    fun field(key: String): JsonObject? =
        prefs.getString(PREFS_PREFIX + key, null)?.let { runCatching { Json.parseToJsonElement(it).jsonObject }.getOrNull() }

    /** The value of [key] when it is there and in range. */
    fun value(key: String): JsonElement? {
        val value = field(key)?.get(VALUE)?.takeIf { it !is JsonNull } ?: return null
        return value.takeIf { isValid(key, it) }
    }

    /** Every stored field object by key. */
    fun all(): Map<String, JsonObject> = KEYS.mapNotNull { key -> field(key)?.let { key to it } }.toMap()

    /** The person's choice. The stamp moves forward so the choice outranks what was synced before. */
    fun choose(key: String, value: JsonElement, nowMs: Long) {
        require(key in KEYS && isValid(key, value)) { "Invalid settings field $key" }
        val stamp = maxOf(nowMs, (clockOf(field(key)) ?: 0L) + 1L)
        store(key, JsonObject(mapOf(VALUE to value, CHANGED_AT to JsonPrimitive(stamp))))
    }

    /**
     * Takes a field object another device wrote when it wins: the larger change time, and on an equal time the
     * larger JSON text. True when this device's field changed.
     */
    fun applyRemote(key: String, remote: JsonObject): Boolean {
        if (key !in KEYS) return false
        val remoteClock = clockOf(remote) ?: return false
        val local = field(key)
        val localClock = clockOf(local)
        val remoteWins = when {
            localClock == null -> true
            remoteClock != localClock -> remoteClock > localClock
            else -> SyncEngine.utf8Greater(canonical(remote[VALUE]), canonical(local?.get(VALUE)))
        }
        if (!remoteWins || remote == local) return false
        store(key, remote)
        return true
    }

    /** True when [local] is the field object that should be on the server instead of [remote]. */
    fun beatsRemote(key: String, remote: JsonObject?): Boolean {
        val local = field(key) ?: return false
        val remoteClock = clockOf(remote) ?: return true
        val localClock = clockOf(local) ?: return false
        return when {
            localClock != remoteClock -> localClock > remoteClock
            else -> SyncEngine.utf8Greater(canonical(local[VALUE]), canonical(remote?.get(VALUE)))
        }
    }

    fun clear() {
        val edit = prefs.edit()
        for (key in KEYS) edit.remove(PREFS_PREFIX + key)
        edit.apply()
    }

    private fun store(key: String, field: JsonObject) {
        prefs.edit().putString(PREFS_PREFIX + key, SyncEngine.canonicalJson(field)).apply()
    }

    private fun canonical(value: JsonElement?): String = SyncEngine.canonicalJson(value ?: JsonNull)

    private fun clockOf(field: JsonObject?): Long? = (field?.get(CHANGED_AT) as? JsonPrimitive)?.longOrNull

    companion object {
        const val VOCABULARY = "vocabulary"
        const val REPLACEMENTS = "replacements"
        const val APP_STYLES = "appStyles"
        const val AUTO_CLEAR_SECONDS = "autoClearSeconds"
        const val CLEAN_LINKS = "cleanLinks"
        const val SPEECH_MODEL = "speechModel"
        const val SPEECH_LANGUAGE = "speechLanguage"
        const val DIGEST = "digest"

        val KEYS: List<String> = listOf(
            VOCABULARY, REPLACEMENTS, APP_STYLES, AUTO_CLEAR_SECONDS, CLEAN_LINKS, SPEECH_MODEL, SPEECH_LANGUAGE, DIGEST,
        )

        const val MAX_VOCABULARY = 500
        const val MAX_REPLACEMENTS = 500
        const val MAX_APP_STYLES = 200
        const val MAX_AUTO_CLEAR_SECONDS = 3600
        const val MAX_DIGEST_MINUTES = 1439
        private const val MAX_TERM = 64
        private const val MAX_SOUNDS_LIKE = 8
        private const val MIN_SOUNDS_LIKE_LENGTH = 2
        private const val MAX_FROM = 128
        private const val MAX_TO = 256
        private const val MAX_APP = 256
        private const val MAX_APP_NAME = 64
        private const val MAX_MODEL_ID = 64
        private const val MAX_LANGUAGE = 35
        private const val AUTO_LANGUAGE = "auto"
        private val MODEL_ID = Regex("[a-z0-9._-]+")
        private const val PREFS_PREFIX = "synced_field_"
        private const val VALUE = "value"
        private const val CHANGED_AT = "changedAt"

        /** The wire name of this platform in an app style. */
        const val PLATFORM = "android"

        fun isValid(key: String, value: JsonElement): Boolean = when (key) {
            VOCABULARY -> value.arrayOfAtMost(MAX_VOCABULARY) { entry ->
                val term = entry.string("term")
                val sounds = (entry as? JsonObject)?.get("soundsLike")?.takeIf { it !is JsonNull }
                term != null && term.characterCount() in 1..MAX_TERM &&
                    (sounds == null || sounds.arrayOfAtMost(MAX_SOUNDS_LIKE) { s ->
                        s.stringValue()?.characterCount() in MIN_SOUNDS_LIKE_LENGTH..MAX_TERM
                    })
            }
            REPLACEMENTS -> value.arrayOfAtMost(MAX_REPLACEMENTS) { entry ->
                entry.string("from")?.characterCount() in 1..MAX_FROM && entry.string("to")?.characterCount() in 0..MAX_TO
            }
            APP_STYLES -> value.arrayOfAtMost(MAX_APP_STYLES) { entry ->
                entry.string("platform") != null && entry.string("app")?.characterCount() in 1..MAX_APP &&
                    entry.string("name")?.characterCount() in 0..MAX_APP_NAME &&
                    entry.string("style")?.let { WritingStyle.fromWire(it) } != null
            }
            AUTO_CLEAR_SECONDS -> (value as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull in 0..MAX_AUTO_CLEAR_SECONDS
            CLEAN_LINKS -> (value as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull != null
            SPEECH_MODEL -> value.stringValue()?.let { it.characterCount() in 1..MAX_MODEL_ID && MODEL_ID.matches(it) } == true
            SPEECH_LANGUAGE -> value.stringValue()?.let { it == AUTO_LANGUAGE || it.characterCount() in 2..MAX_LANGUAGE } == true
            DIGEST -> {
                val obj = value as? JsonObject
                obj?.get("enabled")?.let { (it as? JsonPrimitive)?.takeIf { p -> !p.isString }?.booleanOrNull } != null &&
                    (obj["minutes"] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull in 0..MAX_DIGEST_MINUTES
            }
            else -> false
        }

        private fun JsonElement.stringValue(): String? = (this as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

        private fun JsonElement.string(key: String): String? = (this as? JsonObject)?.get(key)?.stringValue()

        private fun JsonElement.arrayOfAtMost(max: Int, entryIsValid: (JsonElement) -> Boolean): Boolean =
            this is JsonArray && size <= max && all(entryIsValid)

        fun vocabularyOf(value: JsonElement?): List<VocabularyEntry> = (value as? JsonArray).orEmpty().mapNotNull { entry ->
            val term = entry.string("term") ?: return@mapNotNull null
            val sounds = ((entry as JsonObject)["soundsLike"] as? JsonArray).orEmpty().mapNotNull { it.stringValue() }
            VocabularyEntry(term, sounds)
        }

        fun vocabularyJson(entries: List<VocabularyEntry>): JsonArray = JsonArray(
            entries.map { entry ->
                val fields = linkedMapOf<String, JsonElement>("term" to JsonPrimitive(entry.term))
                if (entry.soundsLike.isNotEmpty()) {
                    fields["soundsLike"] = JsonArray(entry.soundsLike.map { JsonPrimitive(it) })
                }
                JsonObject(fields)
            },
        )

        fun replacementsOf(value: JsonElement?): List<WordReplacement> = (value as? JsonArray).orEmpty().mapNotNull { entry ->
            val from = entry.string("from") ?: return@mapNotNull null
            WordReplacement(from, entry.string("to").orEmpty())
        }

        fun replacementsJson(entries: List<WordReplacement>): JsonArray = JsonArray(
            entries.map { JsonObject(mapOf("from" to JsonPrimitive(it.from), "to" to JsonPrimitive(it.to))) },
        )

        fun appStylesOf(value: JsonElement?): List<AppStyle> = (value as? JsonArray).orEmpty().mapNotNull { entry ->
            val style = entry.string("style")?.let { WritingStyle.fromWire(it) } ?: return@mapNotNull null
            AppStyle(
                platform = entry.string("platform") ?: return@mapNotNull null,
                app = entry.string("app") ?: return@mapNotNull null,
                name = entry.string("name").orEmpty(),
                style = style,
            )
        }

        fun appStylesJson(entries: List<AppStyle>): JsonArray = JsonArray(
            entries.map {
                JsonObject(
                    mapOf(
                        "platform" to JsonPrimitive(it.platform),
                        "app" to JsonPrimitive(it.app),
                        "name" to JsonPrimitive(it.name),
                        "style" to JsonPrimitive(it.style.wire),
                    ),
                )
            },
        )

        fun digestOf(value: JsonElement?): DigestSetting? {
            val obj = value as? JsonObject ?: return null
            val enabled = (obj["enabled"] as? JsonPrimitive)?.booleanOrNull ?: return null
            val minutes = (obj["minutes"] as? JsonPrimitive)?.intOrNull ?: return null
            return DigestSetting(enabled, minutes)
        }

        fun digestJson(setting: DigestSetting): JsonObject = JsonObject(
            mapOf("enabled" to JsonPrimitive(setting.enabled), "minutes" to JsonPrimitive(setting.minutes)),
        )
    }
}
