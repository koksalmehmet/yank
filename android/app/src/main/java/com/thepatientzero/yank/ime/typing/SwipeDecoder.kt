// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import androidx.compose.ui.geometry.Offset
import java.util.Locale
import kotlin.math.hypot

/**
 * Turns the line a finger drew across the letter keys into words. Each candidate word is the line through its letters' key
 * centres; both lines are cut into the same number of points and compared, and the language's own liking for the word
 * (and for it after the word before) breaks ties between shapes that nearly match.
 */
internal class SwipeDecoder(private val language: TypingLanguage) {
    /**
     * The likeliest words for [path], best first, at most [limit]. [centres] holds each letter key's centre and [keyWidth] is
     * a key's width, in the same units as the path.
     */
    fun decode(
        path: List<Offset>,
        centres: Map<Char, Offset>,
        keyWidth: Float,
        lexicon: TypingLexicon,
        previousWord: String?,
        limit: Int,
    ): List<String> {
        if (path.size < 2 || keyWidth <= 0f) return emptyList()
        val start = path.first()
        val end = path.last()
        val firsts = keysNear(start, centres, keyWidth)
        val lasts = keysNear(end, centres, keyWidth)
        if (firsts.isEmpty() || lasts.isEmpty()) return emptyList()
        val drawn = resample(path)
        val drawnLength = length(path) / keyWidth
        val scored = ArrayList<Pair<Float, String>>()
        for (word in lexicon.swipeWords(language::keyFor, firsts, lasts, MIN_LETTERS, MAX_LETTERS, previousWord)) {
            val ideal = idealPath(word.text, centres) ?: continue
            if (ideal.size < 2) continue
            val idealLength = length(ideal) / keyWidth
            if (idealLength < drawnLength * MIN_LENGTH_RATIO || idealLength > drawnLength * MAX_LENGTH_RATIO) continue
            val shape = meanDistance(drawn, resample(ideal)) / keyWidth
            if (shape > MAX_SHAPE_DISTANCE) continue
            scored += shape * SHAPE_WEIGHT + word.cost * LANGUAGE_WEIGHT to word.text
        }
        return scored.sortedBy { it.first }.map { it.second }.distinct().take(limit)
    }

    private fun keysNear(point: Offset, centres: Map<Char, Offset>, keyWidth: Float): Set<Char> =
        centres.filter { (_, centre) -> hypot(centre.x - point.x, centre.y - point.y) <= keyWidth * NEAR_KEYS }.keys

    /** The line through [word]'s letters' keys, a letter held on a key counting as that key and an apostrophe as nothing. */
    private fun idealPath(word: String, centres: Map<Char, Offset>): List<Offset>? {
        val points = ArrayList<Offset>(word.length)
        for (letter in word.lowercase(Locale.ROOT)) {
            if (letter == '\'' && centres['\''] == null) continue
            val key = language.keyFor(letter) ?: return null
            val centre = centres[key] ?: return null
            if (points.lastOrNull() != centre) points += centre
        }
        return points
    }

    private fun length(points: List<Offset>): Float {
        var total = 0f
        for (index in 1 until points.size) total += hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)
        return total
    }

    /** [points] as [SAMPLES] points spaced evenly along the line. */
    private fun resample(points: List<Offset>): List<Offset> {
        val total = length(points)
        if (total == 0f) return List(SAMPLES) { points.first() }
        val step = total / (SAMPLES - 1)
        val result = ArrayList<Offset>(SAMPLES)
        result += points.first()
        var carried = 0f
        var previous = points.first()
        var index = 1
        while (index < points.size && result.size < SAMPLES) {
            val next = points[index]
            val segment = hypot(next.x - previous.x, next.y - previous.y)
            if (carried + segment >= step && segment > 0f) {
                val ratio = (step - carried) / segment
                previous = Offset(previous.x + (next.x - previous.x) * ratio, previous.y + (next.y - previous.y) * ratio)
                result += previous
                carried = 0f
            } else {
                carried += segment
                previous = next
                index++
            }
        }
        while (result.size < SAMPLES) result += points.last()
        return result
    }

    private fun meanDistance(first: List<Offset>, second: List<Offset>): Float {
        var total = 0f
        for (index in first.indices) total += hypot(first[index].x - second[index].x, first[index].y - second[index].y)
        return total / first.size
    }

    private companion object {
        const val SAMPLES = 32
        const val MIN_LETTERS = 2
        const val MAX_LETTERS = 24
        const val NEAR_KEYS = 1.1f
        const val MIN_LENGTH_RATIO = 0.55f
        const val MAX_LENGTH_RATIO = 1.8f
        const val MAX_SHAPE_DISTANCE = 1.6f
        const val SHAPE_WEIGHT = 8f
        const val LANGUAGE_WEIGHT = 0.35f
    }
}
