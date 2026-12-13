// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import kotlinx.serialization.Serializable
import java.util.Locale

@Serializable
class SyncRequestHeader(
    val name: String,
    val value: String,
)

object SyncRequestHeaders {
    const val MAX_COUNT = 8
    const val MAX_VALUE_BYTES = 4096

    fun validate(headers: List<SyncRequestHeader>) {
        if (headers.size > MAX_COUNT) throw IllegalArgumentException("At most 8 headers.")
        val names = HashSet<String>()
        for (header in headers) {
            rejection(header)?.let { throw IllegalArgumentException(it) }
            if (!names.add(header.name.lowercase(Locale.ROOT))) {
                throw IllegalArgumentException("Each header name can be used only once.")
            }
        }
    }

    fun canSend(header: SyncRequestHeader): Boolean = rejection(header) == null

    private fun rejection(header: SyncRequestHeader): String? {
        if (header.name.isEmpty() || !header.name.all(::isTokenChar)) {
            return "Enter a valid header name."
        }
        if (isBlocked(header.name)) return "That header name cannot be set."
        if (header.value.any { it != ' ' && it !in '\u0021'..'\u007e' }) {
            return "Header values can only use plain text."
        }
        if (header.value.toByteArray(Charsets.UTF_8).size > MAX_VALUE_BYTES) {
            return "A header value must be at most 4096 bytes."
        }
        return null
    }

    private fun isBlocked(name: String): Boolean {
        val lower = name.lowercase(Locale.ROOT)
        return lower in BLOCKED_NAMES || lower.startsWith("sec-") || lower.startsWith("proxy-")
    }

    private fun isTokenChar(c: Char): Boolean {
        return c in '0'..'9' || c in 'A'..'Z' || c in 'a'..'z' || c in TOKEN_MARKS
    }

    private const val TOKEN_MARKS = "!#\$%&'*+-.^_`|~"
    private val BLOCKED_NAMES = setOf(
        "authorization",
        "dpop",
        "host",
        "content-type",
        "content-length",
        "content-encoding",
        "transfer-encoding",
        "connection",
        "cookie",
        "keep-alive",
        "te",
        "trailer",
        "upgrade",
        "expect",
        "origin",
        "if-match",
        "if-none-match",
        "if-modified-since",
        "if-unmodified-since",
        "if-range",
        "range",
        "yank-enrol",
        "yank-oidc",
        "yank-salt",
        "yank-epoch",
        "yank-local-session",
    )
}
