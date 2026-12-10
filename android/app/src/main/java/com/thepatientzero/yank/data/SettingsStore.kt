// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull

enum class RetentionPeriod(val days: Int, val label: String) {
    WEEK(7, "1 week"),
    MONTH(30, "1 month"),
    QUARTER(90, "3 months"),
    YEAR(365, "1 year"),
    FOREVER(0, "Forever"),
    ;

    /** The window in minutes, as synced settings store it. Zero is forever. */
    val minutes: Long get() = days.toLong() * MINUTES_PER_DAY

    fun isShorterThan(other: RetentionPeriod): Boolean {
        if (days <= 0) return false
        if (other.days <= 0) return true
        return days < other.days
    }

    companion object {
        val DEFAULT: RetentionPeriod = MONTH

        /** A stored value the list no longer offers keeps everything instead of deleting clips. */
        fun fromDays(days: Int): RetentionPeriod = entries.firstOrNull { it.days == days } ?: FOREVER

        private const val MINUTES_PER_DAY = 1440L

        /** The choice a synced record names. Minutes win when their whole days match the days field; otherwise the days are used. */
        fun fromSyncedWindow(minutes: Long?, days: Long?): RetentionPeriod? {
            val usableMinutes = minutes?.takeIf { it >= 0L }
            val usableDays = days?.takeIf { it >= 0L }
            val windowMinutes = when {
                usableMinutes != null &&
                    (usableDays == null || (usableMinutes + MINUTES_PER_DAY - 1L) / MINUTES_PER_DAY == usableDays) -> usableMinutes
                usableDays != null -> usableDays * MINUTES_PER_DAY
                else -> null
            }
            return windowMinutes?.let { fromMinutes(it) }
        }

        /** The choice that keeps at least `minutes`: zero and anything beyond a year become Forever. */
        fun fromMinutes(minutes: Long): RetentionPeriod {
            if (minutes <= 0L) return FOREVER
            return entries.firstOrNull { it != FOREVER && it.minutes >= minutes } ?: FOREVER
        }
    }
}

enum class AppLockTimeout(val seconds: Int) {
    IMMEDIATELY(0),
    ONE_MINUTE(60),
    FIFTEEN_MINUTES(900),
    ONE_HOUR(3600),
    ;

    companion object {
        val DEFAULT: AppLockTimeout = FIFTEEN_MINUTES

        fun fromSeconds(seconds: Int): AppLockTimeout = entries.firstOrNull { it.seconds == seconds } ?: DEFAULT
    }
}

data class YankSettings(
    val retention: RetentionPeriod = RetentionPeriod.DEFAULT,
    /** When the person last chose "Keep clips for". Zero means they never did, so nothing is published. */
    val retentionChosenAtMs: Long = 0L,
    val capturePaused: Boolean = false,
    val forgetSensitive: Boolean = true,
    val firstRunCompleted: Boolean = false,
    val tileAdded: Boolean = false,
    val appLockEnabled: Boolean = false,
    val appLockTimeout: AppLockTimeout = AppLockTimeout.DEFAULT,
    /** Clear the system clipboard this long after a copy. Zero is off. Synced. */
    val autoClearSeconds: Int = 0,
    /** Copy links without tracking parameters. Synced; on when no device has chosen. */
    val cleanLinks: Boolean = true,
    val vocabulary: List<VocabularyEntry> = emptyList(),
    val replacements: List<WordReplacement> = emptyList(),
    /** Every style entry, of every platform: a write keeps the entries of the others. */
    val appStyles: List<AppStyle> = emptyList(),
    /** The speech model chosen on any device, or null for this phone's own default. */
    val speechModel: String? = null,
    val speechLanguage: String = SPEECH_LANGUAGE_AUTO,
    val digest: DigestSetting = DigestSetting.DEFAULT,
    val useProviderForSpeech: Boolean = false,
) {
    /** The styles that apply to apps of this phone. */
    val ownAppStyles: List<AppStyle> get() = appStyles.filter { it.platform == SyncedSettingFields.PLATFORM }

    companion object {
        const val SPEECH_LANGUAGE_AUTO = "auto"
    }
}

class SettingsStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    /** The settings fields beyond "Keep clips for". Their choices sync on the settings record. */
    val syncedFields = SyncedSettingFields(prefs)
    private val _settings = MutableStateFlow(load())
    val settings: StateFlow<YankSettings> = _settings.asStateFlow()

    private fun load(): YankSettings = YankSettings(
        retention = if (prefs.contains(KEY_RETENTION_DAYS)) {
            RetentionPeriod.fromDays(prefs.getInt(KEY_RETENTION_DAYS, RetentionPeriod.DEFAULT.days))
        } else {
            RetentionPeriod.DEFAULT
        },
        retentionChosenAtMs = prefs.getLong(KEY_RETENTION_CHOSEN_AT_MS, 0L),
        capturePaused = prefs.getBoolean(KEY_CAPTURE_PAUSED, false),
        forgetSensitive = prefs.getBoolean(KEY_FORGET_SENSITIVE, true),
        firstRunCompleted = prefs.getBoolean(KEY_FIRST_RUN_COMPLETED, false),
        tileAdded = prefs.getBoolean(KEY_TILE_ADDED, false),
        appLockEnabled = prefs.getBoolean(KEY_APP_LOCK_ENABLED, false),
        appLockTimeout = AppLockTimeout.fromSeconds(
            prefs.getInt(KEY_APP_LOCK_TIMEOUT_SECONDS, AppLockTimeout.DEFAULT.seconds),
        ),
        useProviderForSpeech = prefs.getBoolean(KEY_USE_PROVIDER_FOR_SPEECH, false),
    ).withSyncedFields()

    private fun YankSettings.withSyncedFields(): YankSettings = copy(
        autoClearSeconds = (syncedFields.value(SyncedSettingFields.AUTO_CLEAR_SECONDS) as? JsonPrimitive)?.intOrNull ?: 0,
        cleanLinks = (syncedFields.value(SyncedSettingFields.CLEAN_LINKS) as? JsonPrimitive)?.booleanOrNull ?: true,
        vocabulary = SyncedSettingFields.vocabularyOf(syncedFields.value(SyncedSettingFields.VOCABULARY)),
        replacements = SyncedSettingFields.replacementsOf(syncedFields.value(SyncedSettingFields.REPLACEMENTS)),
        appStyles = SyncedSettingFields.appStylesOf(syncedFields.value(SyncedSettingFields.APP_STYLES)),
        speechModel = (syncedFields.value(SyncedSettingFields.SPEECH_MODEL) as? JsonPrimitive)?.contentOrNull,
        speechLanguage = (syncedFields.value(SyncedSettingFields.SPEECH_LANGUAGE) as? JsonPrimitive)?.contentOrNull
            ?: YankSettings.SPEECH_LANGUAGE_AUTO,
        digest = SyncedSettingFields.digestOf(syncedFields.value(SyncedSettingFields.DIGEST)) ?: DigestSetting.DEFAULT,
    )

    private fun chooseField(key: String, value: JsonElement) {
        syncedFields.choose(key, value, System.currentTimeMillis())
        _settings.value = _settings.value.withSyncedFields()
    }

    fun setAutoClearSeconds(seconds: Int) = chooseField(SyncedSettingFields.AUTO_CLEAR_SECONDS, JsonPrimitive(seconds))

    fun setCleanLinks(enabled: Boolean) = chooseField(SyncedSettingFields.CLEAN_LINKS, JsonPrimitive(enabled))

    fun setVocabulary(entries: List<VocabularyEntry>) =
        chooseField(SyncedSettingFields.VOCABULARY, SyncedSettingFields.vocabularyJson(entries))

    fun setReplacements(entries: List<WordReplacement>) =
        chooseField(SyncedSettingFields.REPLACEMENTS, SyncedSettingFields.replacementsJson(entries))

    fun setAppStyles(entries: List<AppStyle>) =
        chooseField(SyncedSettingFields.APP_STYLES, SyncedSettingFields.appStylesJson(entries))

    fun setSpeechModel(modelId: String) = chooseField(SyncedSettingFields.SPEECH_MODEL, JsonPrimitive(modelId))

    fun setSpeechLanguage(tag: String) = chooseField(SyncedSettingFields.SPEECH_LANGUAGE, JsonPrimitive(tag))

    fun setDigest(setting: DigestSetting) = chooseField(SyncedSettingFields.DIGEST, SyncedSettingFields.digestJson(setting))

    /** Takes the fields another device wrote to the settings record that win over this phone's own. */
    fun applySyncedFields(item: JsonObject) {
        var changed = false
        for (key in SyncedSettingFields.KEYS) {
            val remote = item[key] as? JsonObject ?: continue
            if (syncedFields.applyRemote(key, remote)) changed = true
        }
        if (changed) _settings.value = _settings.value.withSyncedFields()
    }

    /** The person's choice. The stamp always moves forward so the choice outranks what was synced before. */
    fun setRetention(retention: RetentionPeriod) {
        val chosenAt = maxOf(System.currentTimeMillis(), _settings.value.retentionChosenAtMs + 1L)
        storeRetention(retention, chosenAt)
    }

    /** A choice another device synced, kept with the stamp it was made at. */
    fun applySyncedRetention(retention: RetentionPeriod, chosenAtMs: Long) {
        storeRetention(retention, chosenAtMs)
    }

    private fun storeRetention(retention: RetentionPeriod, chosenAtMs: Long) {
        prefs.edit()
            .putInt(KEY_RETENTION_DAYS, retention.days)
            .putLong(KEY_RETENTION_CHOSEN_AT_MS, chosenAtMs)
            .apply()
        _settings.value = _settings.value.copy(retention = retention, retentionChosenAtMs = chosenAtMs)
    }

    /** The server position of the synced settings record last read or written, zero when none. */
    val syncedSettingsPosition: Long get() = prefs.getLong(KEY_SYNCED_SETTINGS_POSITION, 0L)

    /** The synced settings item last read or written, kept so a write carries the keys this app does not know. */
    val syncedSettingsItemJson: String? get() = prefs.getString(KEY_SYNCED_SETTINGS_ITEM, null)

    fun rememberSyncedSettings(position: Long, itemJson: String) {
        prefs.edit()
            .putLong(KEY_SYNCED_SETTINGS_POSITION, position)
            .putString(KEY_SYNCED_SETTINGS_ITEM, itemJson)
            .apply()
    }

    fun forgetSyncedSettings() {
        prefs.edit().remove(KEY_SYNCED_SETTINGS_POSITION).remove(KEY_SYNCED_SETTINGS_ITEM).apply()
    }

    fun setForgetSensitive(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_FORGET_SENSITIVE, enabled).apply()
        _settings.value = _settings.value.copy(forgetSensitive = enabled)
    }

    fun setCapturePaused(paused: Boolean) {
        prefs.edit().putBoolean(KEY_CAPTURE_PAUSED, paused).apply()
        _settings.value = _settings.value.copy(capturePaused = paused)
    }

    fun setFirstRunCompleted(completed: Boolean) {
        prefs.edit().putBoolean(KEY_FIRST_RUN_COMPLETED, completed).apply()
        _settings.value = _settings.value.copy(firstRunCompleted = completed)
    }

    fun setTileAdded(added: Boolean) {
        prefs.edit().putBoolean(KEY_TILE_ADDED, added).apply()
        _settings.value = _settings.value.copy(tileAdded = added)
    }

    fun setAppLockEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_APP_LOCK_ENABLED, enabled).apply()
        _settings.value = _settings.value.copy(appLockEnabled = enabled)
    }

    fun setAppLockTimeout(timeout: AppLockTimeout) {
        prefs.edit().putInt(KEY_APP_LOCK_TIMEOUT_SECONDS, timeout.seconds).apply()
        _settings.value = _settings.value.copy(appLockTimeout = timeout)
    }

    fun setUseProviderForSpeech(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_USE_PROVIDER_FOR_SPEECH, enabled).apply()
        _settings.value = _settings.value.copy(useProviderForSpeech = enabled)
    }

    companion object {
        private const val PREFS_NAME = "yank_settings"
        private const val KEY_RETENTION_DAYS = "retention_days"
        private const val KEY_RETENTION_CHOSEN_AT_MS = "retention_chosen_at_ms"
        private const val KEY_SYNCED_SETTINGS_POSITION = "synced_settings_position"
        private const val KEY_SYNCED_SETTINGS_ITEM = "synced_settings_item"
        private const val KEY_CAPTURE_PAUSED = "capture_paused"
        private const val KEY_FORGET_SENSITIVE = "forget_sensitive"
        private const val KEY_FIRST_RUN_COMPLETED = "first_run_completed"
        private const val KEY_TILE_ADDED = "tile_added"
        private const val KEY_APP_LOCK_ENABLED = "app_lock_enabled"
        private const val KEY_APP_LOCK_TIMEOUT_SECONDS = "app_lock_timeout_seconds"
        private const val KEY_USE_PROVIDER_FOR_SPEECH = "use_provider_for_speech"
    }
}
