// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import java.nio.ByteBuffer

/**
 * A list of lines `word` or `word<TAB>value`, sorted by the UTF-8 bytes of the word, searched in place so a list of a few
 * hundred thousand words needs no more memory than its file. Hex's `.valid`, `.capitals` and `.spellings` files are such
 * lists (MIT, github.com/anomalyco/hex).
 */
internal class SortedWordList(private val data: ByteBuffer) {
    /** The value after the tab of [word]'s line, "" when the line has none, or null when the word is not listed. */
    fun valueOf(word: String): String? {
        val key = word.toByteArray(Charsets.UTF_8)
        var low = 0
        var high = data.limit()
        while (low < high) {
            var start = (low + high) ushr 1
            while (start > low && data.get(start - 1) != NEWLINE) start--
            var end = start
            while (end < data.limit() && data.get(end) != NEWLINE) end++
            var tab = start
            while (tab < end && data.get(tab) != TAB) tab++
            var order = 0
            for (index in 0 until minOf(key.size, tab - start)) {
                order = (data.get(start + index).toInt() and BYTE_MASK) - (key[index].toInt() and BYTE_MASK)
                if (order != 0) break
            }
            if (order == 0) order = (tab - start) - key.size
            if (order == 0) {
                if (tab >= end) return ""
                val value = ByteArray(end - tab - 1)
                for (index in value.indices) value[index] = data.get(tab + 1 + index)
                return String(value, Charsets.UTF_8)
            }
            if (order < 0) low = end + 1 else high = start
        }
        return null
    }

    fun contains(word: String): Boolean = valueOf(word) != null

    private companion object {
        const val NEWLINE: Byte = 10
        const val TAB: Byte = 9
        const val BYTE_MASK = 255
    }
}
