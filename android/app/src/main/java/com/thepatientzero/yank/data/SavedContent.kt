package com.thepatientzero.yank.data

import java.net.URI
import java.net.URISyntaxException

/** What can go into Saved, and how a clip becomes an item of it. */
object SavedContent {
    /** The longest text that becomes an item of Saved. Longer clips stay protected clips. */
    const val CONTENT_LIMIT_BYTES = 64 * 1024

    /** The longest name taken from the first line of a clip. */
    const val NAME_LIMIT = 60

    private const val QUERY_BLANK = "{query}"
    private const val QUERY_STAND_IN = "query"
    private const val ADDRESS_MARK = "://"
    private const val KEYWORD_PREFIX = ';'

    /** The text of a clip that can become an item of Saved, or null for an image and for long or file-backed text. */
    fun textOf(clip: ClipEntity): String? {
        if (clip.type != ClipRepository.TYPE_TEXT || clip.textFilename != null) return null
        val text = clip.textContent ?: return null
        if (text.isBlank() || text.toByteArray(Charsets.UTF_8).size > CONTENT_LIMIT_BYTES) return null
        return text
    }

    /** A link is one word with a scheme and "://" that forms an address. Anything else is text. */
    fun isLink(text: String): Boolean {
        val trimmed = text.trim()
        if (!trimmed.contains(ADDRESS_MARK) || trimmed.any { it.isWhitespace() }) return false
        return try {
            URI(trimmed.replace(QUERY_BLANK, QUERY_STAND_IN)).isAbsolute
        } catch (_: URISyntaxException) {
            false
        }
    }

    /** The first line of [text] as a name, at most [NAME_LIMIT] characters. */
    fun nameFor(text: String): String {
        val line = text.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() }.orEmpty()
        return if (line.characterCount() > NAME_LIMIT) line.takeCharacters(NAME_LIMIT - 1) + "…" else line
    }

    /** A keyword as it is stored: without the leading ";" and without outer blanks. */
    fun keywordFrom(input: String): String = input.trim().trimStart(KEYWORD_PREFIX)
}
