// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.digest

import com.thepatientzero.yank.data.NoticeEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SyncSeedVault
import com.thepatientzero.yank.data.YankDatabase
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/** A to-do of a meeting that is not ticked. */
data class DigestTodo(val meetingId: String, val meetingName: String, val todoId: String, val text: String)

/** A thing saved in the last day. */
data class DigestItem(val id: String, val name: String)

/** The morning card. [overnight] holds one line for each agent run that ended in the last day. */
data class DigestCard(val overnight: List<String>, val todos: List<DigestTodo>, val recent: List<DigestItem>) {
    val isEmpty: Boolean get() = overnight.isEmpty() && todos.isEmpty() && recent.isEmpty()
}

/**
 * Builds the daily digest on this phone from what has synced: agent runs that ended in the last day (the keep-awake notices
 * every device writes), meeting to-dos still open, and a few things saved in the last day. Nothing leaves the phone.
 */
class DigestBuilder(private val database: YankDatabase, private val vault: SyncSeedVault) {
    suspend fun build(nowMs: Long): DigestCard = withContext(Dispatchers.IO) {
        val account = vault.activeAccountIdHex().orEmpty()
        val since = nowMs - DAY_MS
        val overnight = database.noticeDao().getUnexpired(account, nowMs)
            .filter { it.type == NoticeEntity.TYPE_KEEP_AWAKE && it.createdAtMs >= since }
            .sortedByDescending { it.createdAtMs }
            .mapNotNull(::overnightLine)
            .take(MAX_OVERNIGHT)
        val items = database.savedItemDao().getAllLive()
        val todos = items.filter { it.kind == SavedRecord.KIND_MEETING }
            .sortedByDescending { it.updatedAtMs }
            .flatMap { meeting ->
                meeting.record()?.todos.orEmpty().filter { !it.done }.map { DigestTodo(meeting.id, meeting.name, it.id, it.text) }
            }
            .take(MAX_TODOS)
        val recent = items.filter { it.createdAtMs >= since && it.kind != SavedRecord.KIND_MEETING && (it.kind != SavedRecord.KIND_FILE || it.kept) }
            .sortedByDescending { it.createdAtMs }
            .take(MAX_RECENT)
            .map { DigestItem(it.id, it.name) }
        DigestCard(overnight, todos, recent)
    }

    private fun overnightLine(notice: NoticeEntity): String? {
        val detail = notice.detail()
        val agent = (detail["agent"] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() } ?: return notice.title
        val ended = (detail["endedAt"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
        val state = when ((detail["state"] as? JsonPrimitive)?.contentOrNull) {
            "finished" -> "finished"
            "stalled" -> "stalled"
            "failed" -> "failed"
            else -> return notice.title
        }
        return if (ended != null) "$agent $state at ${clock(ended)}" else "$agent $state"
    }

    private fun clock(ms: Long): String =
        Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()).toLocalTime().format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))

    private companion object {
        const val DAY_MS = 24L * 60L * 60L * 1000L
        const val MAX_OVERNIGHT = 5
        const val MAX_TODOS = 8
        const val MAX_RECENT = 3
    }
}
