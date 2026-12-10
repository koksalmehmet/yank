// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.digest

import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.NoticeEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SavedRowWords
import com.thepatientzero.yank.data.SyncSeedVault
import com.thepatientzero.yank.data.YankDatabase
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonPrimitive
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** A to-do of a meeting that is not ticked. */
data class DigestTodo(val meetingId: String, val meetingName: String, val todoId: String, val text: String)

/** A thing saved in the last day. */
data class DigestItem(val id: String, val name: String)

data class DigestBack(val id: String, val name: String, val meta: String)

/** One row of the morning card: what it says, and the time or day beside it. A meeting row has the meeting's [meetingId]. */
data class DigestRow(val title: String, val meta: String, val meetingId: String? = null)

/**
 * The morning card. [runs] has one row for each agent run that ended in the last day, "<Agent> finished: <task>" with the time.
 * [meetings] has one row for each meeting with to-dos open for the person, "N open to-dos for you from <meeting>" with the day.
 */
data class DigestCard(
    val runs: List<DigestRow>,
    val meetings: List<DigestRow>,
    val todos: List<DigestTodo>,
    val recent: List<DigestItem>,
    val back: List<DigestBack>,
) {
    val isEmpty: Boolean get() = runs.isEmpty() && meetings.isEmpty() && recent.isEmpty() && back.isEmpty()
}

/**
 * Builds the daily digest on this phone from what has synced: agent runs that ended in the last day (the keep-awake notices
 * every device writes), meeting to-dos still open, and a few things saved in the last day. Nothing leaves the phone.
 * The rows are worded as on the Mac (`DailyDigest.swift`).
 */
class DigestBuilder(private val database: YankDatabase, private val vault: SyncSeedVault) {
    suspend fun build(nowMs: Long): DigestCard = withContext(Dispatchers.IO) {
        val account = vault.activeAccountIdHex().orEmpty()
        val since = nowMs - DAY_MS
        val runs = database.noticeDao().getUnexpired(account, nowMs)
            .filter { it.type == NoticeEntity.TYPE_KEEP_AWAKE && it.createdAtMs >= since && it.hasRunState() }
            .sortedByDescending { it.createdAtMs }
            .take(MAX_RUNS)
            .map { DigestRow(it.title?.takeIf { title -> title.isNotBlank() } ?: AGENT_RUN, clock(it.createdAtMs)) }
        val items = database.savedItemDao().getAllLive()
        val openByMeeting = items.filter { it.kind == SavedRecord.KIND_MEETING }
            .mapNotNull { entity -> entity.record()?.let { entity to it } }
            .sortedByDescending { (entity, record) -> record.startedAtMs ?: entity.createdAtMs }
            .map { (entity, record) ->
                val open = record.todos.filter { !it.done && (it.owner?.lowercase(Locale.ROOT)?.let { owner -> owner == OWNER_YOU } ?: true) }
                Triple(entity, record.startedAtMs ?: entity.createdAtMs, open.map { DigestTodo(entity.id, entity.name, it.id, it.text) })
            }
            .filter { (_, _, open) -> open.isNotEmpty() }
            .take(MAX_MEETINGS)
        val meetings = openByMeeting.map { (entity, startedAtMs, open) ->
            val noun = if (open.size == 1) "open to-do" else "open to-dos"
            DigestRow("${open.size} $noun for you from ${entity.name.ifBlank { A_MEETING }}", weekday(startedAtMs), entity.id)
        }
        val recent = items.filter { it.createdAtMs >= since && it.kind != SavedRecord.KIND_MEETING && (it.kind != SavedRecord.KIND_FILE || it.kept) }
            .sortedByDescending { it.createdAtMs }
            .take(MAX_RECENT)
            .map { DigestItem(it.id, it.name) }
        val zone = ZoneId.systemDefault()
        val startOfToday = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate().atStartOfDay(zone).toInstant().toEpochMilli()
        val copied = database.clipDao().getLiveTextClipsSince(startOfToday).map { Resurfacing.Copied(it.textContent.orEmpty(), ClipRepository.displayTitle(it)) }
        val back = Resurfacing.pick(items, copied, nowMs, startOfToday).map {
            val saved = "saved ${SavedRowWords.savedDay(it.createdAtMs)}"
            DigestBack(it.id, it.name, if (it.reason == ResurfaceReason.RELATED) "Related · $saved" else saved)
        }
        DigestCard(runs, meetings, openByMeeting.flatMap { it.third }, recent, back)
    }

    /** True for a keep-awake notice that tells how an agent run ended. */
    private fun NoticeEntity.hasRunState(): Boolean = (detail()["state"] as? JsonPrimitive)?.takeIf { it.isString } != null

    private fun clock(ms: Long): String =
        Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()).toLocalTime().format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))

    private fun weekday(ms: Long): String =
        Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()).format(DateTimeFormatter.ofPattern("EEE", Locale.getDefault()))

    private companion object {
        const val DAY_MS = 24L * 60L * 60L * 1000L
        const val MAX_RUNS = 5
        const val MAX_MEETINGS = 3
        const val OWNER_YOU = "you"
        const val AGENT_RUN = "Agent run"
        const val A_MEETING = "a meeting"
        const val MAX_RECENT = 3
    }
}
