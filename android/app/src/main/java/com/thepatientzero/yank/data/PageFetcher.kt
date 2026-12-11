// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.text.Html
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URISyntaxException
import java.net.URL
import java.nio.charset.Charset
import java.util.Locale

/** A page as the reader shows it: its title and the readable text. */
data class ReadablePage(val title: String, val text: String)

/**
 * Fetches a web page from the device that saves it and cuts it down to its readable text. The text is what the reader
 * shows, what read aloud speaks, and what syncs with the page's record; other devices never fetch the page.
 *
 * The page is untrusted. It is read once from left to right by [HtmlScanner], so a page of unclosed tags costs no more than a
 * page of closed ones, and the whole fetch ends after [DEADLINE_MS]; a page that is not read in time is saved without text.
 */
object PageFetcher {
    private const val DEADLINE_MS = 10_000L
    private const val NANOS_PER_MS = 1_000_000L
    private const val CONNECT_TIMEOUT_MS = 15_000
    private const val READ_TIMEOUT_MS = 20_000
    private const val MAX_HTML_BYTES = 4 * 1024 * 1024
    private const val MAX_REDIRECTS = 5
    private const val READ_BUFFER_BYTES = 16 * 1024
    private const val MIN_PARAGRAPH_CHARACTERS = 40
    private const val CHARSET_SNIFF_BYTES = 4096
    private const val USER_AGENT = "Mozilla/5.0 (Linux; Android) Yank"
    private const val DEFAULT_CHARSET = "UTF-8"

    private val DROPPED = setOf("script", "style", "noscript", "svg", "nav", "header", "footer", "aside", "form", "iframe", "template", "select", "button")
    private val ARTICLE = setOf("article")
    private val MAIN = setOf("main")
    private val BLOCKS = setOf("h1", "h2", "h3", "h4", "h5", "h6", "p", "li", "blockquote", "pre", "figcaption")
    private val HEADINGS = setOf("h1", "h2", "h3", "h4", "h5", "h6")
    private val META_CHARSET = Regex("<meta\\b[^>]*charset\\s*=\\s*[\"']?([A-Za-z0-9_\\-]+)", RegexOption.IGNORE_CASE)

    /** The page at [address], or null when it cannot be fetched in time or is not a page of text. */
    suspend fun fetch(address: String): ReadablePage? = withContext(Dispatchers.IO) {
        val deadline = System.nanoTime() + DEADLINE_MS * NANOS_PER_MS
        val html = try {
            download(address, deadline)
        } catch (_: IOException) {
            null
        } catch (_: URISyntaxException) {
            null
        } ?: return@withContext null
        extract(html)
    }

    /** The title and readable text of an HTML document. */
    fun extract(html: String): ReadablePage {
        val withoutComments = withoutComments(html)
        val dropper = HtmlScanner(withoutComments)
        val cleaned = StringBuilder(withoutComments.length)
        var copied = 0
        dropper.forEachElement(DROPPED, 0, withoutComments.length) { element ->
            cleaned.append(withoutComments, copied, element.start).append(' ')
            copied = element.end
            true
        }
        cleaned.append(withoutComments, copied, withoutComments.length)
        val page = HtmlScanner(cleaned.toString())
        val end = page.length

        val title = page.title()
        var article: Pair<Int, Int>? = null
        page.forEachElement(ARTICLE, 0, end) { element ->
            val longest = article?.let { it.second - it.first } ?: -1
            if (element.innerEnd - element.innerStart > longest) article = element.innerStart to element.innerEnd
            true
        }
        var main: Pair<Int, Int>? = null
        if (article == null) {
            page.forEachElement(MAIN, 0, end) { element ->
                main = element.innerStart to element.innerEnd
                false
            }
        }
        val container = article ?: main ?: page.bodyRange() ?: (0 to end)

        val paragraphs = mutableListOf<String>()
        page.forEachElement(BLOCKS, container.first, container.second) { element ->
            val text = page.plainText(element.innerStart, element.innerEnd)
            if (text.isNotEmpty() && (element.name in HEADINGS || text.length >= MIN_PARAGRAPH_CHARACTERS)) paragraphs += text
            true
        }
        val text = if (paragraphs.isNotEmpty()) paragraphs.joinToString("\n\n") else page.plainText(container.first, container.second)
        return ReadablePage(title, text)
    }

    /** [html] without its comments; a comment that never ends takes the rest of the page with it. */
    private fun withoutComments(html: String): String {
        val kept = StringBuilder(html.length)
        var at = 0
        while (true) {
            val open = html.indexOf("<!--", at)
            if (open < 0) {
                kept.append(html, at, html.length)
                break
            }
            kept.append(html, at, open)
            val close = html.indexOf("-->", open + "<!--".length)
            if (close < 0) break
            at = close + "-->".length
        }
        return kept.toString()
    }

    private suspend fun download(start: String, deadline: Long): String? {
        var address = start
        repeat(MAX_REDIRECTS + 1) {
            val remainingMs = (deadline - System.nanoTime()) / NANOS_PER_MS
            if (remainingMs <= 0) return null
            val url = URL(address)
            if (url.protocol != "http" && url.protocol != "https") return null
            val connection = url.openConnection() as HttpURLConnection
            val outcome = coroutineScope<Download> {
                // A server that answers slowly byte by byte cannot hold the read past the deadline: the connection is cut.
                val guard = launch {
                    delay(remainingMs)
                    connection.disconnect()
                }
                try {
                    connection.instanceFollowRedirects = false
                    connection.connectTimeout = minOf(CONNECT_TIMEOUT_MS.toLong(), remainingMs).toInt()
                    connection.readTimeout = minOf(READ_TIMEOUT_MS.toLong(), remainingMs).toInt()
                    connection.setRequestProperty("User-Agent", USER_AGENT)
                    connection.setRequestProperty("Accept", "text/html,application/xhtml+xml")
                    val status = connection.responseCode
                    if (status in REDIRECTS) {
                        val location = connection.getHeaderField("Location") ?: return@coroutineScope Download.Failed
                        Download.Redirect(URI(address).resolve(location).toString())
                    } else if (status != HttpURLConnection.HTTP_OK) {
                        Download.Failed
                    } else {
                        val type = connection.contentType?.lowercase(Locale.ROOT).orEmpty()
                        if (!type.startsWith("text/html") && !type.startsWith("application/xhtml")) return@coroutineScope Download.Failed
                        val bytes = connection.inputStream.use { readBounded(it) } ?: return@coroutineScope Download.Failed
                        Download.Page(String(bytes, charsetOf(type, bytes)))
                    }
                } finally {
                    guard.cancel()
                    connection.disconnect()
                }
            }
            when (outcome) {
                is Download.Page -> return outcome.html
                is Download.Redirect -> address = outcome.address
                Download.Failed -> return null
            }
        }
        return null
    }

    private sealed interface Download {
        data class Page(val html: String) : Download
        data class Redirect(val address: String) : Download
        data object Failed : Download
    }

    private val REDIRECTS = setOf(
        HttpURLConnection.HTTP_MOVED_PERM,
        HttpURLConnection.HTTP_MOVED_TEMP,
        HttpURLConnection.HTTP_SEE_OTHER,
        307,
        308,
    )

    private fun readBounded(input: java.io.InputStream): ByteArray? {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(READ_BUFFER_BYTES)
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            if (out.size() + read > MAX_HTML_BYTES) return null
            out.write(buffer, 0, read)
        }
        return out.toByteArray()
    }

    private fun charsetOf(contentType: String, bytes: ByteArray): Charset {
        val declared = contentType.substringAfter("charset=", "").substringBefore(';').trim().trim('"')
            .ifEmpty { META_CHARSET.find(String(bytes, 0, minOf(bytes.size, CHARSET_SNIFF_BYTES), Charsets.ISO_8859_1))?.groupValues?.get(1) }
        return try {
            Charset.forName(declared ?: DEFAULT_CHARSET)
        } catch (_: IllegalArgumentException) {
            Charset.forName(DEFAULT_CHARSET)
        }
    }
}

/**
 * Reads the tags of a page from left to right. It never searches backwards or tries a pattern again at every start, so a page of
 * unclosed tags costs no more than a page of closed ones: the ">" that ends a tag is looked up once for all tags in a row, and a
 * name that has no closing tag left is not searched for again.
 */
private class HtmlScanner(private val text: String) {
    class Tag(val name: String, val isClosing: Boolean, val start: Int, val end: Int)

    /** An element from its opening tag to the first closing tag of the same name. */
    class Element(val name: String, val start: Int, val innerStart: Int, val innerEnd: Int, val end: Int)

    val length: Int get() = text.length

    private var greaterThan = -1
    private var greaterThanSearchedFrom = 0
    /** From this index on, the page has no ">" left. */
    private var noneFrom = Int.MAX_VALUE

    /** The tag that starts at [start], which holds "<". Null when it is not a tag or has no ">". */
    fun tagAt(start: Int): Tag? {
        var index = start + 1
        val isClosing = index < text.length && text[index] == '/'
        if (isClosing) index++
        val nameStart = index
        if (index >= text.length || !text[index].isAsciiLetter()) return null
        while (index < text.length && (text[index].isAsciiLetter() || text[index] in '0'..'9')) index++
        val close = greaterThanFrom(index)
        if (close < 0) return null
        return Tag(text.substring(nameStart, index).lowercase(Locale.ROOT), isClosing, start, close + 1)
    }

    /** The first tag that starts at or after [from] and ends at or before [limit]. */
    fun nextTag(from: Int, limit: Int): Tag? {
        var at = from
        while (at < limit) {
            val open = text.indexOf('<', at)
            if (open < 0 || open >= limit) return null
            val tag = tagAt(open)
            if (tag != null && tag.end <= limit) return tag
            at = open + 1
        }
        return null
    }

    /** The first closing tag called [name] that starts at or after [from] and ends at or before [limit]. */
    fun closingTag(name: String, from: Int, limit: Int): Tag? {
        var at = from
        while (true) {
            val tag = nextTag(at, limit) ?: return null
            if (tag.isClosing && tag.name == name) return tag
            // Step one character, not past the tag: in a script "a<b" looks like a tag that would swallow the real closing tag.
            at = tag.start + 1
        }
    }

    /**
     * Calls [onElement] for each element called one of [names] between [from] and [limit], in order; elements inside one that was
     * passed are not visited. An opening tag with no closing tag left starts no element. [onElement] returns false to stop.
     */
    fun forEachElement(names: Set<String>, from: Int, limit: Int, onElement: (Element) -> Boolean) {
        val withoutClosing = mutableSetOf<String>()
        var at = from
        while (true) {
            val tag = nextTag(at, limit) ?: return
            at = tag.end
            if (tag.isClosing || tag.name !in names || tag.name in withoutClosing) continue
            val close = closingTag(tag.name, tag.end, limit)
            if (close == null) {
                withoutClosing += tag.name
                continue
            }
            if (!onElement(Element(tag.name, tag.start, tag.end, close.start, close.end))) return
            at = close.end
        }
    }

    /** The page's title: the `og:title` the page names, else the text of its `title` element. */
    fun title(): String {
        var at = 0
        var titleRange: Pair<Int, Int>? = null
        var titleSearched = false
        while (true) {
            val tag = nextTag(at, text.length) ?: break
            at = tag.end
            if (tag.isClosing) continue
            if (tag.name == "meta") {
                val attributes = attributes(tag)
                if (attributes["property"]?.equals("og:title", ignoreCase = true) == true) {
                    attributes["content"]?.let { return plainFragment(it) }
                }
            } else if (tag.name == "title" && !titleSearched) {
                titleSearched = true
                val close = closingTag("title", tag.end, text.length)
                if (close != null) titleRange = tag.end to close.start
            }
        }
        return titleRange?.let { plainText(it.first, it.second) }.orEmpty()
    }

    /** The inside of the first `body` element, up to its closing tag or the end of the page; null when there is none. */
    fun bodyRange(): Pair<Int, Int>? {
        var at = 0
        while (true) {
            val tag = nextTag(at, text.length) ?: return null
            if (!tag.isClosing && tag.name == "body") {
                return tag.end to (closingTag("body", tag.end, text.length)?.start ?: text.length)
            }
            at = tag.end
        }
    }

    /** The text between [from] and [limit]: tags removed, entities decoded, white space collapsed. */
    fun plainText(from: Int, limit: Int): String {
        val out = StringBuilder()
        var at = from
        while (at < limit) {
            val open = text.indexOf('<', at)
            if (open < 0 || open >= limit) {
                out.append(text, at, limit)
                break
            }
            out.append(text, at, open)
            val tag = tagAt(open)
            val declarationEnd = declarationEnd(open)
            at = when {
                tag != null && tag.end <= limit -> {
                    out.append(' ')
                    tag.end
                }
                declarationEnd in 1..limit -> {
                    out.append(' ')
                    declarationEnd
                }
                else -> {
                    out.append('<')
                    open + 1
                }
            }
        }
        return collapse(out.toString())
    }

    /** The attributes of [tag] by lower-case name, with their values as written. A name given twice keeps its first value. */
    private fun attributes(tag: Tag): Map<String, String> {
        val found = HashMap<String, String>()
        val end = tag.end - 1
        var index = tag.start + 1
        while (index < end && (text[index].isAsciiLetter() || text[index] in '0'..'9')) index++
        while (index < end) {
            while (index < end && (text[index].isWhitespace() || text[index] == '/')) index++
            if (index >= end) break
            val nameStart = index
            while (index < end && !text[index].isWhitespace() && text[index] != '=' && text[index] != '/') index++
            val name = text.substring(nameStart, index).lowercase(Locale.ROOT)
            while (index < end && text[index].isWhitespace()) index++
            var value = ""
            if (index < end && text[index] == '=') {
                index++
                while (index < end && text[index].isWhitespace()) index++
                if (index < end && (text[index] == '"' || text[index] == '\'')) {
                    val quote = text[index]
                    val valueStart = index + 1
                    var valueEnd = valueStart
                    while (valueEnd < end && text[valueEnd] != quote) valueEnd++
                    value = text.substring(valueStart, valueEnd)
                    index = valueEnd + 1
                } else {
                    val valueStart = index
                    while (index < end && !text[index].isWhitespace()) index++
                    value = text.substring(valueStart, index)
                }
            }
            if (name.isNotEmpty()) found.putIfAbsent(name, value)
        }
        return found
    }

    /** The text of an attribute value: entities decoded, white space collapsed. */
    private fun plainFragment(fragment: String): String = collapse(fragment)

    private fun collapse(raw: String): String {
        val decoded = if ('&' in raw) Html.fromHtml(raw, Html.FROM_HTML_MODE_LEGACY).toString() else raw
        return SPACES.replace(decoded, " ").trim()
    }

    /** The index just after the ">" of a "<!DOCTYPE ...>" or "<?xml ...?>" that starts at [open]; 0 when there is none. */
    private fun declarationEnd(open: Int): Int {
        if (open + 1 >= text.length || (text[open + 1] != '!' && text[open + 1] != '?')) return 0
        val close = greaterThanFrom(open + 2)
        return if (close < 0) 0 else close + 1
    }

    private fun greaterThanFrom(index: Int): Int {
        if (index >= noneFrom) return -1
        if (greaterThan >= index && greaterThanSearchedFrom <= index) return greaterThan
        val found = text.indexOf('>', index)
        if (found < 0) {
            noneFrom = minOf(noneFrom, index)
            return -1
        }
        greaterThan = found
        greaterThanSearchedFrom = index
        return found
    }

    private fun Char.isAsciiLetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'

    private companion object {
        val SPACES = Regex("[\\s\\u00A0]+")
    }
}
