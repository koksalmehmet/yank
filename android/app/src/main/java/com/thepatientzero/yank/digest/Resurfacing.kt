// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.digest

import com.thepatientzero.yank.data.SavedContent
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRecord
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

enum class ResurfaceReason { RELATED, DAY, WEEK }

data class Resurfaced(val id: String, val name: String, val createdAtMs: Long, val reason: ResurfaceReason)

object Resurfacing {
    const val MAX_RESURFACED = 3

    private const val DAY_MS = 24L * 60L * 60L * 1000L
    private const val WEEK_MS = 7L * DAY_MS
    private const val SHARED_WORDS = 3
    private const val MIN_WORD_LENGTH = 3
    private const val WWW = "www."
    private val WORD = Regex("[\\p{L}\\p{N}]+")
    private val BACK_KINDS = setOf(SavedRecord.KIND_NOTE, SavedRecord.KIND_PAGE, SavedRecord.KIND_FILE, SavedRecord.KIND_VOICE)

    data class Copied(val text: String, val title: String)

    fun pick(items: List<SavedItemEntity>, copiedToday: List<Copied>, nowMs: Long, startOfTodayMs: Long): List<Resurfaced> {
        val copiedHosts = copiedToday.mapNotNull { hostOf(it.text) }.toSet()
        val copiedWords = copiedToday.map { wordsOf(it.title) }
        val candidates = items.filter { it.kind in BACK_KINDS && (it.kind != SavedRecord.KIND_FILE || it.kept) }
            .mapNotNull { entity -> entity.record()?.takeIf { it.openedAtMs == null && it.dismissedAtMs == null }?.let { entity to it } }
        val related = candidates
            .filter { (entity, record) ->
                entity.createdAtMs < startOfTodayMs && isRelated(record, entity.name, copiedHosts, copiedWords)
            }
            .sortedBy { (entity, _) -> entity.createdAtMs }
            .map { (entity, _) -> Resurfaced(entity.id, entity.name, entity.createdAtMs, ResurfaceReason.RELATED) }
        val due = candidates
            .mapNotNull { (entity, _) ->
                val age = nowMs - entity.createdAtMs
                val reason = when {
                    age in WEEK_MS until WEEK_MS + DAY_MS -> ResurfaceReason.WEEK
                    age in DAY_MS until 2 * DAY_MS -> ResurfaceReason.DAY
                    else -> null
                }
                reason?.let { Resurfaced(entity.id, entity.name, entity.createdAtMs, it) }
            }
            .sortedBy { it.createdAtMs }
        return (related + due).distinctBy { it.id }.take(MAX_RESURFACED)
    }

    private fun isRelated(record: SavedRecord, name: String, copiedHosts: Set<String>, copiedWords: List<Set<String>>): Boolean {
        val host = record.address?.let(::hostOf)
        if (host != null && host in copiedHosts) return true
        val words = wordsOf(name)
        return copiedWords.any { copied -> copied.count { it in words } >= SHARED_WORDS }
    }

    private fun wordsOf(text: String): Set<String> =
        WORD.findAll(text.lowercase(Locale.ROOT)).map { it.value }.filter { it.length >= MIN_WORD_LENGTH }.toSet()

    private fun hostOf(text: String): String? {
        val trimmed = text.trim()
        if (!SavedContent.isLink(trimmed)) return null
        val host = try {
            URI(trimmed).host
        } catch (_: URISyntaxException) {
            null
        } ?: return null
        return host.lowercase(Locale.ROOT).removePrefix(WWW).ifEmpty { null }
    }
}
