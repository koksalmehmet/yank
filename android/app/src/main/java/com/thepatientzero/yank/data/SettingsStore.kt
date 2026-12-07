// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class RetentionPeriod(val days: Int, val label: String) {
    WEEK(7, "1 week"),
    MONTH(30, "1 month"),
    QUARTER(90, "3 months"),
    YEAR(365, "1 year"),
    FOREVER(0, "Forever"),
    ;

    fun isShorterThan(other: RetentionPeriod): Boolean {
        if (days <= 0) return false
        if (other.days <= 0) return true
        return days < other.days
    }

    companion object {
        val DEFAULT: RetentionPeriod = MONTH

        /** A stored value the list no longer offers keeps everything instead of deleting clips. */
        fun fromDays(days: Int): RetentionPeriod = entries.firstOrNull { it.days == days } ?: FOREVER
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
    val capturePaused: Boolean = false,
    val forgetSensitive: Boolean = true,
    val firstRunCompleted: Boolean = false,
    val tileAdded: Boolean = false,
    val appLockEnabled: Boolean = false,
    val appLockTimeout: AppLockTimeout = AppLockTimeout.DEFAULT,
)

class SettingsStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val _settings = MutableStateFlow(load())
    val settings: StateFlow<YankSettings> = _settings.asStateFlow()

    private fun load(): YankSettings = YankSettings(
        retention = if (prefs.contains(KEY_RETENTION_DAYS)) {
            RetentionPeriod.fromDays(prefs.getInt(KEY_RETENTION_DAYS, RetentionPeriod.DEFAULT.days))
        } else {
            RetentionPeriod.DEFAULT
        },
        capturePaused = prefs.getBoolean(KEY_CAPTURE_PAUSED, false),
        forgetSensitive = prefs.getBoolean(KEY_FORGET_SENSITIVE, true),
        firstRunCompleted = prefs.getBoolean(KEY_FIRST_RUN_COMPLETED, false),
        tileAdded = prefs.getBoolean(KEY_TILE_ADDED, false),
        appLockEnabled = prefs.getBoolean(KEY_APP_LOCK_ENABLED, false),
        appLockTimeout = AppLockTimeout.fromSeconds(
            prefs.getInt(KEY_APP_LOCK_TIMEOUT_SECONDS, AppLockTimeout.DEFAULT.seconds),
        ),
    )

    fun setRetention(retention: RetentionPeriod) {
        prefs.edit().putInt(KEY_RETENTION_DAYS, retention.days).apply()
        _settings.value = _settings.value.copy(retention = retention)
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

    companion object {
        private const val PREFS_NAME = "yank_settings"
        private const val KEY_RETENTION_DAYS = "retention_days"
        private const val KEY_CAPTURE_PAUSED = "capture_paused"
        private const val KEY_FORGET_SENSITIVE = "forget_sensitive"
        private const val KEY_FIRST_RUN_COMPLETED = "first_run_completed"
        private const val KEY_TILE_ADDED = "tile_added"
        private const val KEY_APP_LOCK_ENABLED = "app_lock_enabled"
        private const val KEY_APP_LOCK_TIMEOUT_SECONDS = "app_lock_timeout_seconds"
    }
}
