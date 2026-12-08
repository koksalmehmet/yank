// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.text.Html
import kotlinx.coroutines.Dispatchers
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
 */
object PageFetcher {
    private const val CONNECT_TIMEOUT_MS = 15_000
    private const val READ_TIMEOUT_MS = 20_000
    private const val MAX_HTML_BYTES = 4 * 1024 * 1024
    private const val MAX_REDIRECTS = 5
    private const val READ_BUFFER_BYTES = 16 * 1024
    private const val MIN_PARAGRAPH_CHARACTERS = 40
    private const val USER_AGENT = "Mozilla/5.0 (Linux; Android) Yank"
    private const val DEFAULT_CHARSET = "UTF-8"

    private val BLOCKS_TO_DROP = Regex(
        "<(script|style|noscript|svg|nav|header|footer|aside|form|iframe|template|select|button)\\b[^>]*>.*?</\\1\\s*>",
        setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
    )
    private val COMMENTS = Regex("<!--.*?-->", RegexOption.DOT_MATCHES_ALL)
    private val ARTICLE = Regex("<article\\b[^>]*>(.*?)</article\\s*>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    private val MAIN = Regex("<main\\b[^>]*>(.*?)</main\\s*>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    private val BODY = Regex("<body\\b[^>]*>(.*?)(</body\\s*>|$)", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    private val BLOCK = Regex(
        "<(h[1-6]|p|li|blockquote|pre|figcaption)\\b[^>]*>(.*?)</\\1\\s*>",
        setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
    )
    private val TAG = Regex("<[^>]+>")
    private val TITLE = Regex("<title\\b[^>]*>(.*?)</title\\s*>", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
    private val OG_TITLE = Regex(
        "<meta\\b[^>]*property\\s*=\\s*[\"']og:title[\"'][^>]*content\\s*=\\s*[\"']([^\"']*)[\"'][^>]*>",
        RegexOption.IGNORE_CASE,
    )
    private val META_CHARSET = Regex("<meta\\b[^>]*charset\\s*=\\s*[\"']?([A-Za-z0-9_\\-]+)", RegexOption.IGNORE_CASE)
    private val SPACES = Regex("[\\s\\u00A0]+")
    private val HEADING = Regex("h[1-6]", RegexOption.IGNORE_CASE)

    /** The page at [address], or null when it cannot be fetched or is not a page of text. */
    suspend fun fetch(address: String): ReadablePage? = withContext(Dispatchers.IO) {
        val html = try {
            download(address)
        } catch (_: IOException) {
            null
        } catch (_: URISyntaxException) {
            null
        } ?: return@withContext null
        extract(html)
    }

    /** The title and readable text of an HTML document. */
    fun extract(html: String): ReadablePage {
        val title = (OG_TITLE.find(html)?.groupValues?.get(1) ?: TITLE.find(html)?.groupValues?.get(1))
            ?.let(::plain).orEmpty()
        val cleaned = BLOCKS_TO_DROP.replace(COMMENTS.replace(html, ""), "")
        val container = ARTICLE.findAll(cleaned).map { it.groupValues[1] }.maxByOrNull { it.length }
            ?: MAIN.find(cleaned)?.groupValues?.get(1)
            ?: BODY.find(cleaned)?.groupValues?.get(1)
            ?: cleaned
        val paragraphs = BLOCK.findAll(container).mapNotNull { match ->
            val text = plain(match.groupValues[2])
            val isHeading = HEADING.matches(match.groupValues[1])
            text.takeIf { it.isNotEmpty() && (isHeading || it.length >= MIN_PARAGRAPH_CHARACTERS) }
        }.toList()
        val text = if (paragraphs.isNotEmpty()) paragraphs.joinToString("\n\n") else plain(container)
        return ReadablePage(title, text)
    }

    /** The text of an HTML fragment: tags removed, entities decoded, white space collapsed. */
    private fun plain(fragment: String): String =
        SPACES.replace(Html.fromHtml(TAG.replace(fragment, " "), Html.FROM_HTML_MODE_LEGACY).toString(), " ").trim()

    private fun download(start: String): String? {
        var address = start
        repeat(MAX_REDIRECTS + 1) {
            val url = URL(address)
            if (url.protocol != "http" && url.protocol != "https") return null
            val connection = url.openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = CONNECT_TIMEOUT_MS
                connection.readTimeout = READ_TIMEOUT_MS
                connection.setRequestProperty("User-Agent", USER_AGENT)
                connection.setRequestProperty("Accept", "text/html,application/xhtml+xml")
                val status = connection.responseCode
                if (status in REDIRECTS) {
                    val location = connection.getHeaderField("Location") ?: return null
                    address = URI(address).resolve(location).toString()
                    return@repeat
                }
                if (status != HttpURLConnection.HTTP_OK) return null
                val type = connection.contentType?.lowercase(Locale.ROOT).orEmpty()
                if (!type.startsWith("text/html") && !type.startsWith("application/xhtml")) return null
                val bytes = connection.inputStream.use { readBounded(it) } ?: return null
                return String(bytes, charsetOf(type, bytes))
            } finally {
                connection.disconnect()
            }
        }
        return null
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
            .ifEmpty { META_CHARSET.find(String(bytes, 0, minOf(bytes.size, 4096), Charsets.ISO_8859_1))?.groupValues?.get(1) }
        return try {
            Charset.forName(declared ?: DEFAULT_CHARSET)
        } catch (_: IllegalArgumentException) {
            Charset.forName(DEFAULT_CHARSET)
        }
    }
}
