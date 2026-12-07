// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.util.Log
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Date
import java.util.Locale
import java.util.TimeZone

data class SnippetExpansion(
    val beforeCursor: String,
    val afterCursor: String,
) {
    val fullText: String get() = beforeCursor + afterCursor
}

/** Text with blanks. {query} takes the text on the clipboard, percent-encoded when the text is a link address. */
class SnippetTemplate(rawText: String, private val encodeQuery: Boolean = false) {
    private sealed interface Part {
        data class Literal(val value: String) : Part
        data object DateShort : Part
        data object TimeShort : Part
        data class FormattedDate(val pattern: String) : Part
        data object Clipboard : Part
        data object Query : Part
        data object Cursor : Part
    }

    private val parts: List<Part> = parse(rawText)

    val usesClipboard: Boolean = parts.any { it is Part.Clipboard || it is Part.Query }

    fun expand(
        clipboard: String,
        now: Instant = Instant.now(),
        locale: Locale = Locale.getDefault(),
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): SnippetExpansion {
        val before = StringBuilder()
        val after = StringBuilder()
        var cursorPlaced = false

        for (part in parts) {
            val target = if (cursorPlaced) after else before
            when (part) {
                is Part.Literal -> target.append(part.value)
                Part.Clipboard -> target.append(clipboard)
                Part.Query -> target.append(
                    if (encodeQuery) URLEncoder.encode(clipboard, Charsets.UTF_8.name()) else clipboard,
                )
                Part.Cursor -> cursorPlaced = true
                Part.DateShort -> {
                    val formatted = DateTimeFormatter.ofLocalizedDate(FormatStyle.SHORT)
                        .withLocale(locale)
                        .format(now.atZone(zoneId))
                    target.append(formatted)
                }
                Part.TimeShort -> {
                    val formatted = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)
                        .withLocale(locale)
                        .format(now.atZone(zoneId))
                    target.append(formatted)
                }
                is Part.FormattedDate -> {
                    val formatted = try {
                        SimpleDateFormat(part.pattern, locale).apply {
                            timeZone = TimeZone.getTimeZone(zoneId)
                        }.format(Date.from(now))
                    } catch (error: IllegalArgumentException) {
                        Log.w(TAG, "Invalid snippet date pattern ${part.pattern}: ${error.message}")
                        "{date:${part.pattern}}"
                    }
                    target.append(formatted)
                }
            }
        }
        return SnippetExpansion(beforeCursor = before.toString(), afterCursor = after.toString())
    }

    companion object {
        private const val TAG = "YankSnippetTemplate"
        private const val DATE_PREFIX = "date:"

        private fun parse(text: String): List<Part> {
            val result = ArrayList<Part>()
            val literal = StringBuilder()
            var index = 0
            while (index < text.length) {
                val ch = text[index]
                val next = index + 1
                if ((ch == '{' || ch == '}') && next < text.length && text[next] == ch) {
                    literal.append(ch)
                    index = next + 1
                    continue
                }
                if (ch == '{') {
                    var scan = next
                    while (scan < text.length && text[scan] != '}' && text[scan] != '{') {
                        scan += 1
                    }
                    if (scan < text.length && text[scan] == '}') {
                        if (literal.isNotEmpty()) {
                            result.add(Part.Literal(literal.toString()))
                            literal.clear()
                        }
                        val token = text.substring(next, scan)
                        result.add(tokenToPart(token))
                        index = scan + 1
                        continue
                    }
                }
                literal.append(ch)
                index += 1
            }
            if (literal.isNotEmpty()) {
                result.add(Part.Literal(literal.toString()))
            }
            return result
        }

        private fun tokenToPart(token: String): Part = when {
            token == "date" -> Part.DateShort
            token == "time" -> Part.TimeShort
            token == "clipboard" -> Part.Clipboard
            token == "query" -> Part.Query
            token == "cursor" -> Part.Cursor
            token.startsWith(DATE_PREFIX) && token.length > DATE_PREFIX.length ->
                Part.FormattedDate(token.removePrefix(DATE_PREFIX))
            else -> Part.Literal("{$token}")
        }
    }
}

private const val KEYWORD_PREFIX = ";"

/** A Saved keyword as the boards write it: ";addr". */
fun snippetKeywordLabel(keyword: String?): String? {
    val trimmed = keyword?.trim().orEmpty()
    if (trimmed.isEmpty()) return null
    return if (trimmed.startsWith(KEYWORD_PREFIX)) trimmed else KEYWORD_PREFIX + trimmed
}
