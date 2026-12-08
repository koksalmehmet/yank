// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import android.content.Context
import java.util.Locale

/**
 * The words this phone's keyboard has learned from what the person types: kept on the phone only, never synced, and never
 * taken from password, address or number fields. The person can clear them in Dictation settings.
 */
class LearnedWords(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private var counts: MutableMap<String, Int> = load()

    /** The learned words, most used first. */
    @Synchronized
    fun words(): List<String> = counts.entries.sortedByDescending { it.value }.map { it.key }

    /** Counts one more use of [word], a word the model does not know. It is suggested after [LEARN_AFTER] uses, so a slip is not kept. */
    @Synchronized
    fun saw(word: String, knownWord: Boolean) {
        val lower = word.lowercase(Locale.ROOT)
        if (knownWord || lower.length < MIN_LENGTH || lower.length > MAX_LENGTH || lower.any { !it.isLetter() && it != '\'' }) return
        counts[lower] = (counts[lower] ?: 0) + 1
        if (counts.size > MAX_WORDS) {
            counts = counts.entries.sortedByDescending { it.value }.take(MAX_WORDS).associate { it.key to it.value }.toMutableMap()
        }
        save()
    }

    /** Words typed often enough to suggest. */
    @Synchronized
    fun learned(): List<String> = counts.filterValues { it >= LEARN_AFTER }.entries.sortedByDescending { it.value }.map { it.key }

    @Synchronized
    fun clear() {
        counts = mutableMapOf()
        prefs.edit().remove(KEY_WORDS).apply()
    }

    private fun load(): MutableMap<String, Int> {
        val raw = prefs.getString(KEY_WORDS, null) ?: return mutableMapOf()
        return raw.lineSequence().mapNotNull { line ->
            val parts = line.split('\t')
            val count = parts.getOrNull(1)?.toIntOrNull()
            if (parts.size == 2 && count != null) parts[0] to count else null
        }.toMap().toMutableMap()
    }

    private fun save() {
        prefs.edit().putString(KEY_WORDS, counts.entries.joinToString("\n") { "${it.key}\t${it.value}" }).apply()
    }

    private companion object {
        const val PREFS_NAME = "typing_learned_words"
        const val KEY_WORDS = "words"
        const val LEARN_AFTER = 2
        const val MIN_LENGTH = 2
        const val MAX_LENGTH = 24
        const val MAX_WORDS = 2000
    }
}
