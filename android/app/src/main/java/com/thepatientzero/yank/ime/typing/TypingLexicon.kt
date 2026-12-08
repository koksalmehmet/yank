// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import android.content.res.AssetManager
import java.io.FileNotFoundException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

/**
 * One language's word model for the keyboard: Hex's HXTM v3 file (MIT, github.com/anomalyco/hex; word counts from the Google
 * Books Ngram corpus and other corpora, see assets/licenses/typing-credits.txt). Words are stored sorted by their letter
 * codes with a quantized unigram cost, and word pairs as sorted rows, so the file is searched in place.
 *
 * Layout (little endian): magic "HXTM", version 3, word count, pair count, blob size, alphabet size, language, the
 * alphabet (character, code, base), word offsets, unigram costs, pair row offsets, pair second words, pair costs, and the
 * words' letter codes.
 */
internal class TypingLexicon private constructor(
    private val data: ByteBuffer,
    private val valid: SortedWordList,
    private val capitals: SortedWordList?,
    private val spellings: SortedWordList?,
    private val blocked: Set<String>,
) {
    private val words = int(WORDS_AT)
    private val pairs = int(PAIRS_AT)
    private val blobBytes = int(BLOB_AT)
    private val alphabet = int(ALPHABET_AT)
    private val chars = CharArray(alphabet + 1)
    private val codes = HashMap<Char, Int>()
    private val starts = HEADER_BYTES + ALPHABET_ENTRY_BYTES * alphabet
    private val uni = starts + 4 * (words + 1)
    private val rows = (uni + words + 3) and -4
    private val seconds = rows + 4 * (words + 1)
    private val bi = seconds + 4 * pairs
    private val blob = bi + pairs

    init {
        require(int(0) == MAGIC && int(VERSION_AT) == VERSION && words in 1..MAX_WORDS && alphabet in 1..MAX_ALPHABET) {
            "Not a word model this build reads"
        }
        require(blob.toLong() + blobBytes == data.limit().toLong()) { "The word model is cut short" }
        for (index in 0 until alphabet) {
            val at = HEADER_BYTES + index * ALPHABET_ENTRY_BYTES
            val code = u8(at + 4)
            require(code in 1..alphabet)
            chars[code] = int(at).toChar()
            codes[chars[code]] = code
        }
    }

    private fun u8(at: Int) = data.get(at).toInt() and BYTE_MASK
    private fun int(at: Int) = data.getInt(at)
    private fun start(word: Int) = int(starts + 4 * word)
    private fun length(word: Int) = start(word + 1) - start(word)
    private fun code(word: Int, depth: Int) = u8(blob + start(word) + depth)
    private fun unigram(word: Int) = u8(uni + word)

    /** The word at [word] as text. */
    fun text(word: Int): String = buildString {
        for (at in start(word) until start(word + 1)) append(chars[u8(blob + at)])
    }

    private fun codesOf(spelling: String): IntArray? {
        val result = IntArray(spelling.length)
        for (index in spelling.indices) result[index] = codes[spelling[index]] ?: return null
        return result
    }

    /** Compares the first [limit] letter codes of [word] with [target]; a shorter word sorts before a longer one. */
    private fun compare(word: Int, target: IntArray, limit: Int): Int {
        val size = minOf(length(word), limit)
        for (depth in 0 until minOf(size, target.size)) {
            val difference = code(word, depth) - target[depth]
            if (difference != 0) return difference
        }
        return size - minOf(target.size, limit)
    }

    /** The index of [spelling] (lower case) in the model, or -1. */
    fun index(spelling: String): Int {
        val target = codesOf(spelling) ?: return -1
        var low = 0
        var high = words
        while (low < high) {
            val middle = (low + high) ushr 1
            if (compare(middle, target, Int.MAX_VALUE) < 0) low = middle + 1 else high = middle
        }
        return if (low < words && length(low) == target.size && compare(low, target, Int.MAX_VALUE) == 0) low else -1
    }

    /** Whether [spelling] (lower case) is a word: in the model, the spelling list, or a name the person's keyboard learned. */
    fun isWord(spelling: String): Boolean = index(spelling) >= 0 || valid.contains(spelling)

    /** The range of word indexes that start with [prefix] (lower case), or null when none do. */
    private fun range(prefix: String): IntRange? {
        val target = codesOf(prefix) ?: return null
        var low = 0
        var high = words
        while (low < high) {
            val middle = (low + high) ushr 1
            if (compare(middle, target, Int.MAX_VALUE) < 0) low = middle + 1 else high = middle
        }
        val first = low
        high = words
        while (low < high) {
            val middle = (low + high) ushr 1
            if (compare(middle, target, target.size) <= 0) low = middle + 1 else high = middle
        }
        return if (first < low) first until low else null
    }

    private fun pairCost(previous: Int, word: Int): Int {
        if (previous < 0) return -1
        var low = int(rows + 4 * previous)
        var high = int(rows + 4 * (previous + 1))
        val end = high
        while (low < high) {
            val middle = (low + high) ushr 1
            if (int(seconds + 4 * middle) < word) low = middle + 1 else high = middle
        }
        return if (low < end && int(seconds + 4 * low) == word) u8(bi + low) else -1
    }

    /** How unlikely [word] is after [previous], lower is likelier. Pairs the model knows beat the plain word cost. */
    private fun rank(previous: Int, word: Int): Int {
        val plain = unigram(word) + BACKOFF_COST
        val pair = pairCost(previous, word)
        val cost = if (pair >= 0) minOf(plain, pair) else plain
        return cost * RANK_SCALE + unigram(word)
    }

    private fun isBlocked(word: Int): Boolean = text(word) in blocked

    /** Up to [limit] words that continue [prefix] (lower case), likeliest first, given the word before. */
    fun completions(prefix: String, previousWord: String?, limit: Int, learned: Collection<String>): List<String> {
        val previous = previousWord?.let { index(it.lowercase(Locale.ROOT)) } ?: -1
        val found = ArrayList<Pair<Int, String>>()
        for (word in learned) {
            if (word.length > prefix.length && word.startsWith(prefix) && word !in blocked) found += LEARNED_RANK to word
        }
        range(prefix)?.let { range ->
            val best = ArrayList<Pair<Int, Int>>(limit + 1)
            for (word in range) {
                val extra = length(word) - prefix.length
                if (extra < 1 || extra > MAX_EXTRA_LETTERS) continue
                val score = rank(previous, word)
                if (best.size == limit && score >= best.last().first) continue
                if (isBlocked(word)) continue
                val at = best.indexOfFirst { it.first > score }
                if (at >= 0) best.add(at, score to word) else best.add(score to word)
                if (best.size > limit) best.removeAt(limit)
            }
            for ((score, word) in best) found += score to text(word)
        }
        return found.sortedBy { it.first }.map { it.second }.distinct().take(limit)
    }

    /** The likeliest words after [previousWord], for the strip before the next word starts. */
    fun nextWords(previousWord: String, limit: Int): List<String> {
        val previous = index(previousWord.lowercase(Locale.ROOT))
        if (previous < 0) return emptyList()
        val best = ArrayList<Pair<Int, Int>>(limit + 1)
        for (at in int(rows + 4 * previous) until int(rows + 4 * (previous + 1))) {
            val word = int(seconds + 4 * at)
            val cost = u8(bi + at)
            if (best.size == limit && cost >= best.last().first) continue
            if (isBlocked(word)) continue
            val place = best.indexOfFirst { it.first > cost }
            if (place >= 0) best.add(place, cost to word) else best.add(cost to word)
            if (best.size > limit) best.removeAt(limit)
        }
        return best.map { text(it.second) }
    }

    /**
     * The spelling the language gives a lower-case [word] when it has one of its own ("chatgpt" is "ChatGPT") or when books
     * nearly always write it with a capital (German nouns, names), else null.
     */
    fun properName(word: String): String? {
        spellings?.valueOf(word)?.takeIf { it.isNotEmpty() }?.let { return it }
        val share = capitals?.valueOf(word)?.toIntOrNull() ?: return null
        return if (share >= ALWAYS_CAPITAL_SHARE) word.replaceFirstChar { it.uppercase(Locale.ROOT) } else null
    }

    /** A word the swipe decoder weighs: its text and how unlikely the language finds it after [previousWord], in nats. */
    data class SwipeWord(val text: String, val cost: Float)

    /**
     * The words whose first letter sits on one of the keys [firsts] and last letter on one of [lasts] ([keyOf] says which key a
     * letter is typed on), between [minLength] and [maxLength] letters, for the swipe decoder to compare with the path.
     * [previousWord] makes a word that often follows it cost less.
     */
    fun swipeWords(
        keyOf: (Char) -> Char?,
        firsts: Set<Char>,
        lasts: Set<Char>,
        minLength: Int,
        maxLength: Int,
        previousWord: String?,
    ): List<SwipeWord> {
        val previous = previousWord?.let { index(it.lowercase(Locale.ROOT)) } ?: -1
        val found = ArrayList<SwipeWord>()
        for (first in alphabetChars()) {
            if (keyOf(first) !in firsts) continue
            val range = range(first.toString()) ?: continue
            for (word in range) {
                val size = length(word)
                if (size < minLength || size > maxLength) continue
                if (keyOf(chars[code(word, size - 1)]) !in lasts) continue
                val text = text(word)
                if (text in blocked) continue
                val plain = unigram(word) + BACKOFF_COST
                val pair = pairCost(previous, word)
                found += SwipeWord(text, (if (pair in 0 until plain) pair else plain) / COST_UNITS_PER_NAT)
            }
        }
        return found
    }

    /**
     * The one-edit fix for [typed] when it is not a word: the likeliest word that is a deletion, a swap of neighbours, a
     * substitution or an insertion away, or null. A word the person typed with capitals is left alone.
     */
    fun correction(typed: String, previousWord: String?, learned: Collection<String>): String? {
        val lower = typed.lowercase(Locale.ROOT)
        if (lower.length < MIN_CORRECTED_LENGTH || lower.any { !it.isLetter() && it != '\'' }) return null
        if (isWord(lower) || lower in learned) return null
        val previous = previousWord?.let { index(it.lowercase(Locale.ROOT)) } ?: -1
        var bestWord: String? = null
        var bestRank = Int.MAX_VALUE
        fun consider(candidate: String) {
            val at = index(candidate)
            if (at < 0 || unigram(at) > MAX_CORRECTION_COST || isBlocked(at)) return
            val score = rank(previous, at)
            if (score < bestRank) {
                bestRank = score
                bestWord = candidate
            }
        }
        for (cut in lower.indices) consider(lower.removeRange(cut, cut + 1))
        for (swap in 0 until lower.length - 1) {
            consider(lower.substring(0, swap) + lower[swap + 1] + lower[swap] + lower.substring(swap + 2))
        }
        for (position in 0..lower.length) {
            for (letter in alphabetChars()) {
                consider(lower.substring(0, position) + letter + lower.substring(position))
                if (position < lower.length) consider(lower.substring(0, position) + letter + lower.substring(position + 1))
            }
        }
        val fixed = bestWord ?: return null
        return when {
            typed.length > 1 && typed.all { it.isUpperCase() } -> fixed.uppercase(Locale.ROOT)
            typed.first().isUpperCase() -> fixed.replaceFirstChar { it.uppercase(Locale.ROOT) }
            else -> fixed
        }
    }

    private fun alphabetChars(): CharArray = chars.copyOfRange(1, chars.size)

    companion object {
        private const val MAGIC = 0x4d545848
        private const val VERSION = 3
        private const val VERSION_AT = 4
        private const val WORDS_AT = 8
        private const val PAIRS_AT = 12
        private const val BLOB_AT = 16
        private const val ALPHABET_AT = 20
        private const val HEADER_BYTES = 28
        private const val ALPHABET_ENTRY_BYTES = 8
        private const val MAX_WORDS = 250_000
        private const val MAX_ALPHABET = 255
        private const val BYTE_MASK = 255
        private const val BACKOFF_COST = 7
        private const val RANK_SCALE = 256
        private const val LEARNED_RANK = -1
        private const val MAX_EXTRA_LETTERS = 10
        private const val MIN_CORRECTED_LENGTH = 2
        private const val MAX_CORRECTION_COST = 110
        private const val ASSET_DIRECTORY = "typing"
        private const val ALWAYS_CAPITAL_SHARE = 90
        private const val COST_UNITS_PER_NAT = 8f

        /** Reads a language's model, spelling lists and blocked words from the app's assets. */
        fun load(assets: AssetManager, language: TypingLanguage): TypingLexicon {
            fun bytes(name: String): ByteArray = assets.open("$ASSET_DIRECTORY/${language.code}.$name").use { it.readBytes() }
            fun list(name: String): SortedWordList? = try {
                SortedWordList(ByteBuffer.wrap(bytes(name)))
            } catch (_: FileNotFoundException) {
                null
            }
            val model = ByteBuffer.wrap(bytes("hextm")).order(ByteOrder.LITTLE_ENDIAN)
            val blocked = assets.open("$ASSET_DIRECTORY/never-suggest.tsv").bufferedReader().useLines { lines ->
                lines.filter { !it.startsWith("#") }.mapNotNull { line ->
                    val parts = line.split('\t')
                    if (parts.size == 3 && (parts[0] == "*" || parts[0] == language.code) && ' ' !in parts[2]) {
                        parts[2].lowercase(Locale.ROOT)
                    } else {
                        null
                    }
                }.toHashSet()
            }
            return TypingLexicon(model, list("valid") ?: SortedWordList(ByteBuffer.allocate(0)), list("capitals"), list("spellings"), blocked)
        }
    }
}
