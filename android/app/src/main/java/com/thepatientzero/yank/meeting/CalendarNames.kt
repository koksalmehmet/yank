// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.meeting

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.provider.CalendarContract
import android.util.Log
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Names a meeting after the calendar event that is on now, when the person has let Yank read the calendar. */
object CalendarNames {
    private const val TAG = "YankCalendar"
    private const val EARLY_START_MS = 10L * 60L * 1000L
    private const val SEARCH_WINDOW_MS = 12L * 60L * 60L * 1000L

    fun hasPermission(context: Context): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED

    /** The title of the event running at [nowMs] (or starting within ten minutes), or null. The one that began last wins. */
    suspend fun eventTitleAt(context: Context, nowMs: Long): String? = withContext(Dispatchers.IO) {
        if (!hasPermission(context)) return@withContext null
        val range = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .also {
                ContentUris.appendId(it, nowMs - SEARCH_WINDOW_MS)
                ContentUris.appendId(it, nowMs + SEARCH_WINDOW_MS)
            }
            .build()
        val projection = arrayOf(CalendarContract.Instances.TITLE, CalendarContract.Instances.BEGIN, CalendarContract.Instances.END)
        try {
            context.contentResolver.query(
                range,
                projection,
                "${CalendarContract.Instances.ALL_DAY} = 0",
                null,
                "${CalendarContract.Instances.BEGIN} DESC",
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val title = cursor.getString(0)?.trim().orEmpty()
                    val begin = cursor.getLong(1)
                    val end = cursor.getLong(2)
                    if (title.isNotEmpty() && nowMs >= begin - EARLY_START_MS && nowMs <= end) return@withContext title
                }
                null
            }
        } catch (error: SecurityException) {
            Log.w(TAG, "The calendar could not be read: ${error.message}")
            null
        }
    }
}
