// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import android.text.format.DateFormat
import android.text.format.Formatter
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.TextStyle
import java.time.temporal.ChronoUnit
import java.util.Locale

/** The words a Saved row shows beside its name, the same as on the Mac and the iPhone: "note", "saved 7 Nov", "meeting · 38 min". */
object SavedRowWords {
    private const val DAY_SKELETON = "dMMM"
    private const val MS_PER_MINUTE = 60_000L

    /** A due day this close after the meeting is shown as a weekday; a later one as a date. */
    private const val WEEKDAY_WINDOW_DAYS = 6L

    /** The words for [record], or null for a kind this build does not show. A file with no size has none. */
    fun detail(context: Context, record: SavedRecord): String? = when (record.kind) {
        SavedRecord.KIND_NOTE -> "note"
        SavedRecord.KIND_PAGE -> "saved ${day(record.createdAtMs)}"
        SavedRecord.KIND_MEETING -> meeting(record)
        SavedRecord.KIND_FILE -> record.size?.let { Formatter.formatShortFileSize(context, it) }
        else -> null
    }

    /** Who a to-do belongs to and the day it is due, as "You · Fri" or "You · 19 Dec"; null when it has neither. */
    fun detail(todo: SavedTodo, meetingMs: Long): String? {
        val due = todo.due?.let { dueWords(it, meetingMs) }
        return listOfNotNull(todo.owner?.takeIf { it.isNotBlank() }, due).joinToString(" · ").ifEmpty { null }
    }

    private fun dueWords(dueMs: Long, meetingMs: Long): String {
        val zone = ZoneId.systemDefault()
        val dueDay = Instant.ofEpochMilli(dueMs).atZone(zone).toLocalDate()
        val daysAfter = ChronoUnit.DAYS.between(Instant.ofEpochMilli(meetingMs).atZone(zone).toLocalDate(), dueDay)
        return if (daysAfter in 0..WEEKDAY_WINDOW_DAYS) dueDay.dayOfWeek.getDisplayName(TextStyle.SHORT, Locale.getDefault()) else day(dueMs)
    }

    private fun meeting(record: SavedRecord): String {
        val started = record.startedAtMs ?: return "meeting"
        val ended = record.endedAtMs ?: return "meeting · ${day(started)}"
        val minutes = maxOf(1L, (ended - started) / MS_PER_MINUTE)
        return "meeting · $minutes min"
    }

    private fun day(ms: Long): String {
        val locale = Locale.getDefault()
        val formatter = DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(locale, DAY_SKELETON), locale)
        return formatter.format(Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()))
    }
}
