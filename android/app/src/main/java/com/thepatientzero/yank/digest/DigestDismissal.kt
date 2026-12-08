// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.digest

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.time.LocalDate

/** Remembers on this phone which day the person closed the digest card on the clip list, so it comes back the next morning. */
class DigestDismissal(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val closed = MutableStateFlow(prefs.getString(KEY_DAY, null))

    /** The day the card was last closed, as an ISO date, or null. */
    val closedDay: StateFlow<String?> = closed

    fun dismissToday() {
        val today = LocalDate.now().toString()
        prefs.edit().putString(KEY_DAY, today).apply()
        closed.value = today
    }

    private companion object {
        const val PREFS_NAME = "digest_card"
        const val KEY_DAY = "closed_day"
    }
}
