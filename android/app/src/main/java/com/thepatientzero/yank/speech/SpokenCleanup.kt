// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import com.thepatientzero.yank.data.WordReplacement
import com.thepatientzero.yank.data.WritingStyle
import java.util.Locale

/**
 * The rule-based clean-up of dictated text (WI-0174): fillers out, punctuation said aloud turned into marks, spacing and
 * capitals put right, then the person's own word replacements. It works on the English the engine writes; for other
 * languages only spacing, capitals and replacements apply. No AI is involved.
 */
object SpokenCleanup {
    private val FILLERS = Regex("\\b(?:um+|uh+|er+|erm|ah+|hmm+|mm+)\\b[,.]?\\s*", RegexOption.IGNORE_CASE)
    private val SPOKEN_MARKS: List<Pair<Regex, String>> = listOf(
        "new paragraph" to "\n\n",
        "new line" to "\n",
        "question mark" to "?",
        "exclamation mark" to "!",
        "exclamation point" to "!",
        "full stop" to ".",
        "period" to ".",
        "comma" to ",",
        "semicolon" to ";",
        "colon" to ":",
        "open quote" to "“",
        "close quote" to "”",
    ).map { (words, mark) -> Regex("\\s*\\b${Regex.escape(words)}\\b[,.]?", RegexOption.IGNORE_CASE) to mark }

    private val SPACE_BEFORE_MARK = Regex("\\s+([,.;:!?])")
    private val MARK_WITHOUT_SPACE = Regex("([,;:!?])(?=[\\p{L}\\p{N}])")
    private val SENTENCE_START = Regex("(^|[.!?]\\s+|\\n\\s*)(\\p{Ll})")
    private val LONE_I = Regex("\\bi\\b")
    private val SPACES = Regex("[ \\t]+")

    /** Cleans [raw]. [style] `VERBATIM` keeps the words as heard and applies only the replacements. */
    fun clean(raw: String, replacements: List<WordReplacement>, style: WritingStyle?, english: Boolean): String {
        var text = raw.trim()
        if (text.isEmpty()) return ""
        if (style == WritingStyle.VERBATIM) return applyReplacements(text, replacements)
        if (english) {
            text = FILLERS.replace(text, "")
            for ((pattern, mark) in SPOKEN_MARKS) text = pattern.replace(text, Regex.escapeReplacement(mark))
            text = LONE_I.replace(text, "I")
        }
        text = SPACE_BEFORE_MARK.replace(text, "$1")
        val spaced = text
        text = MARK_WITHOUT_SPACE.replace(spaced) { match ->
            val inNumber = match.range.first > 0 && spaced[match.range.first - 1].isDigit() && spaced[match.range.last + 1].isDigit()
            if (inNumber) match.value else match.value + " "
        }
        text = SPACES.replace(text, " ").replace(" \n", "\n").replace("\n ", "\n").trim()
        text = SENTENCE_START.replace(text) { match -> match.groupValues[1] + match.groupValues[2].uppercase(Locale.ROOT) }
        text = applyReplacements(text, replacements)
        if (style == WritingStyle.CASUAL) text = text.trimEnd('.')
        return text
    }

    /** Swaps each whole word or phrase the person listed, ignoring case in the word that was heard. */
    fun applyReplacements(text: String, replacements: List<WordReplacement>): String {
        var result = text
        for (replacement in replacements) {
            if (replacement.from.isBlank()) continue
            val pattern = Regex("(?<![\\p{L}\\p{N}])${Regex.escape(replacement.from)}(?![\\p{L}\\p{N}])", RegexOption.IGNORE_CASE)
            result = pattern.replace(result, Regex.escapeReplacement(replacement.to))
        }
        return result
    }
}
