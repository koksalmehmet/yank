// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class YankAccent(
    val id: String,
    val label: String,
    val fillRgb: Long,
    val onAccentRgb: Long,
    val lightForegroundRgb: Long,
    val darkForegroundRgb: Long,
) {
    AMBER("amber", "Amber", 0xFFFBBF24, 0xFF1A1916, 0xFF826312, 0xFFFBBF24),
    TERRACOTTA("terracotta", "Terracotta", 0xFFE2683C, 0xFF1A1916, 0xFFB24A22, 0xFFF08A5D),
    ROSE("rose", "Rose", 0xFFF43F5E, 0xFF1A1916, 0xFFC02B47, 0xFFFB7185),
    PLUM("plum", "Plum", 0xFFA855F7, 0xFF000000, 0xFF8B3FD6, 0xFFC084FC),
    INDIGO("indigo", "Indigo", 0xFF6366F1, 0xFF000000, 0xFF4F46E5, 0xFF818CF8),
    TEAL("teal", "Teal", 0xFF14B8A6, 0xFF1A1916, 0xFF0A7066, 0xFF2DD4BF),
    FOREST("forest", "Forest", 0xFF22A06B, 0xFF1A1916, 0xFF0A7853, 0xFF34D399),
    GRAPHITE("graphite", "Graphite", 0xFF64748B, 0xFFFFFFFF, 0xFF5C6A7F, 0xFF94A3B8),
    ;

    companion object {
        fun fromId(id: String?): YankAccent = entries.firstOrNull { it.id == id } ?: AMBER
    }
}

enum class HistoryClipLimit(val count: Int, val label: String) {
    CLIPS_100(100, "100 clips"),
    CLIPS_500(500, "500 clips"),
    CLIPS_1000(1000, "1,000 clips"),
    UNLIMITED(0, "No limit"),
    ;

    fun isLowerThan(other: HistoryClipLimit): Boolean {
        if (count <= 0) return false
        if (other.count <= 0) return true
        return count < other.count
    }

    companion object {
        val DEFAULT: HistoryClipLimit = CLIPS_1000

        fun fromCount(count: Int): HistoryClipLimit = entries.firstOrNull { it.count == count } ?: DEFAULT
    }
}

enum class RetentionPeriod(val days: Int, val label: String) {
    DAYS_7(7, "7 days"),
    DAYS_30(30, "30 days"),
    DAYS_90(90, "90 days"),
    FOREVER(0, "Forever"),
    ;

    fun isShorterThan(other: RetentionPeriod): Boolean {
        if (days <= 0) return false
        if (other.days <= 0) return true
        return days < other.days
    }

    companion object {
        fun fromDays(days: Int): RetentionPeriod = entries.firstOrNull { it.days == days } ?: DAYS_30
    }
}

enum class AppLockTimeout(val seconds: Int, val label: String) {
    IMMEDIATELY(0, "Immediately"),
    ONE_MINUTE(60, "1 minute"),
    FIFTEEN_MINUTES(900, "15 minutes"),
    ONE_HOUR(3600, "1 hour"),
    ;

    companion object {
        val DEFAULT: AppLockTimeout = FIFTEEN_MINUTES

        fun fromSeconds(seconds: Int): AppLockTimeout = entries.firstOrNull { it.seconds == seconds } ?: DEFAULT
    }
}

data class YankSettings(
    val accent: YankAccent = YankAccent.AMBER,
    val useDynamicColor: Boolean = true,
    val hapticsEnabled: Boolean = true,
    val historyLimit: HistoryClipLimit = HistoryClipLimit.DEFAULT,
    val retention: RetentionPeriod = RetentionPeriod.DAYS_30,
    val capturePaused: Boolean = false,
    val captureOnOpen: Boolean = true,
    val firstRunCompleted: Boolean = false,
    val tileAdded: Boolean = false,
    val appLockEnabled: Boolean = false,
    val appLockTimeout: AppLockTimeout = AppLockTimeout.DEFAULT,
)

class SettingsStore(context: Context) {
    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val _settings = MutableStateFlow(load())
    val settings: StateFlow<YankSettings> = _settings.asStateFlow()

    private fun resolveHistoryLimit(): HistoryClipLimit {
        if (prefs.contains(KEY_HISTORY_LIMIT_COUNT)) {
            return HistoryClipLimit.fromCount(
                prefs.getInt(KEY_HISTORY_LIMIT_COUNT, HistoryClipLimit.DEFAULT.count),
            )
        }
        val isExistingInstall = prefs.all.isNotEmpty() ||
            appContext.getDatabasePath(YankDatabase.DATABASE_NAME).exists()
        val initial = if (isExistingInstall) HistoryClipLimit.UNLIMITED else HistoryClipLimit.DEFAULT
        prefs.edit().putInt(KEY_HISTORY_LIMIT_COUNT, initial.count).apply()
        return initial
    }

    private fun load(): YankSettings = YankSettings(
        accent = YankAccent.fromId(prefs.getString(KEY_ACCENT, YankAccent.AMBER.id)),
        useDynamicColor = prefs.getBoolean(KEY_DYNAMIC_COLOR, true),
        hapticsEnabled = prefs.getBoolean(KEY_HAPTICS, true),
        historyLimit = resolveHistoryLimit(),
        retention = RetentionPeriod.fromDays(prefs.getInt(KEY_RETENTION_DAYS, RetentionPeriod.DAYS_30.days)),
        capturePaused = prefs.getBoolean(KEY_CAPTURE_PAUSED, false),
        captureOnOpen = prefs.getBoolean(KEY_CAPTURE_ON_OPEN, true),
        firstRunCompleted = prefs.getBoolean(KEY_FIRST_RUN_COMPLETED, false),
        tileAdded = prefs.getBoolean(KEY_TILE_ADDED, false),
        appLockEnabled = prefs.getBoolean(KEY_APP_LOCK_ENABLED, false),
        appLockTimeout = AppLockTimeout.fromSeconds(
            prefs.getInt(KEY_APP_LOCK_TIMEOUT_SECONDS, AppLockTimeout.DEFAULT.seconds),
        ),
    )

    fun setAccent(accent: YankAccent) {
        prefs.edit().putString(KEY_ACCENT, accent.id).apply()
        _settings.value = _settings.value.copy(accent = accent)
    }

    fun setUseDynamicColor(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_DYNAMIC_COLOR, enabled).apply()
        _settings.value = _settings.value.copy(useDynamicColor = enabled)
    }

    fun setHapticsEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_HAPTICS, enabled).apply()
        _settings.value = _settings.value.copy(hapticsEnabled = enabled)
    }

    fun setHistoryLimit(limit: HistoryClipLimit) {
        prefs.edit().putInt(KEY_HISTORY_LIMIT_COUNT, limit.count).apply()
        _settings.value = _settings.value.copy(historyLimit = limit)
    }

    fun setRetention(retention: RetentionPeriod) {
        prefs.edit().putInt(KEY_RETENTION_DAYS, retention.days).apply()
        _settings.value = _settings.value.copy(retention = retention)
    }

    fun setCapturePaused(paused: Boolean) {
        prefs.edit().putBoolean(KEY_CAPTURE_PAUSED, paused).apply()
        _settings.value = _settings.value.copy(capturePaused = paused)
    }

    fun setCaptureOnOpen(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_CAPTURE_ON_OPEN, enabled).apply()
        _settings.value = _settings.value.copy(captureOnOpen = enabled)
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

    companion object {
        private const val PREFS_NAME = "yank_settings"
        private const val KEY_ACCENT = "accent"
        private const val KEY_DYNAMIC_COLOR = "dynamic_color"
        private const val KEY_HAPTICS = "haptics"
        private const val KEY_HISTORY_LIMIT_COUNT = "history_limit_count"
        private const val KEY_RETENTION_DAYS = "retention_days"
        private const val KEY_CAPTURE_PAUSED = "capture_paused"
        private const val KEY_CAPTURE_ON_OPEN = "capture_on_open"
        private const val KEY_FIRST_RUN_COMPLETED = "first_run_completed"
        private const val KEY_TILE_ADDED = "tile_added"
        private const val KEY_APP_LOCK_ENABLED = "app_lock_enabled"
        private const val KEY_APP_LOCK_TIMEOUT_SECONDS = "app_lock_timeout_seconds"
    }
}
