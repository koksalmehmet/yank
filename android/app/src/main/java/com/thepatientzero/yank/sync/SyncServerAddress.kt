// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import java.net.IDN

class SyncServerAddress private constructor(val canonical: String) {
    val bytes: ByteArray get() = canonical.toByteArray(Charsets.US_ASCII)

    override fun toString(): String = canonical
    override fun equals(other: Any?): Boolean = other is SyncServerAddress && canonical == other.canonical
    override fun hashCode(): Int = canonical.hashCode()

    companion object {
        private const val DEFAULT_HTTPS_PORT = 443
        private const val DEFAULT_HTTP_PORT = 80
        private const val MAX_PORT = 65535
        private const val MAX_DNS_LENGTH = 253
        private const val MAX_LABEL_LENGTH = 63
        private const val IPV6_GROUP_COUNT = 8
        private const val IPV6_PIECE_MAX_HEX_DIGITS = 4

        fun parse(input: String, allowEmulatorHost: Boolean = false): SyncServerAddress {
            val trimmed = input.trim()
            val sepIndex = trimmed.indexOf("://")
            if (sepIndex <= 0) throw IllegalArgumentException("Server address must start with https://")
            val scheme = trimmed.substring(0, sepIndex).lowercase()
            if (scheme != "https" && scheme != "http") {
                throw IllegalArgumentException("Unsupported scheme: $scheme")
            }
            var authority = trimmed.substring(sepIndex + 3)
            if (authority.endsWith("/")) authority = authority.dropLast(1)
            if (authority.isEmpty() || authority.any { it <= ' ' || it in "/?#@%\\" }) {
                throw IllegalArgumentException("Server address must not include a path or credentials")
            }

            val host: String
            val loopback: Boolean
            val portPart: String
            if (authority.startsWith("[")) {
                val closeIndex = authority.indexOf(']')
                if (closeIndex < 0) throw IllegalArgumentException("Malformed IPv6 host")
                val literal = authority.substring(1, closeIndex).lowercase()
                val groups = parseIpv6(literal) ?: throw IllegalArgumentException("Invalid IPv6 address")
                host = "[${serializeIpv6(groups)}]"
                loopback = isIpv6Loopback(groups)
                portPart = authority.substring(closeIndex + 1)
            } else {
                val colonIndex = authority.indexOf(':')
                val rawHost = if (colonIndex >= 0) authority.substring(0, colonIndex) else authority
                val asciiHost = try {
                    IDN.toASCII(rawHost, IDN.USE_STD3_ASCII_RULES).lowercase()
                } catch (error: Exception) {
                    throw IllegalArgumentException("Invalid host name", error)
                }
                if (!isValidDnsHost(asciiHost)) throw IllegalArgumentException("Invalid host name")
                host = asciiHost
                val ipv4 = parseIpv4(asciiHost)
                loopback = asciiHost == "localhost" ||
                    (ipv4 != null && ipv4[0] == 127) ||
                    (allowEmulatorHost && asciiHost == "10.0.2.2")
                portPart = if (colonIndex >= 0) authority.substring(colonIndex) else ""
            }

            val port = if (portPart.isEmpty()) {
                if (scheme == "https") DEFAULT_HTTPS_PORT else DEFAULT_HTTP_PORT
            } else {
                if (!portPart.startsWith(":")) throw IllegalArgumentException("Invalid port")
                val digits = portPart.substring(1)
                if (digits.isEmpty() || !digits.all { it in '0'..'9' }) {
                    throw IllegalArgumentException("Invalid port")
                }
                val parsed = digits.toIntOrNull()
                if (parsed == null || parsed !in 1..MAX_PORT) throw IllegalArgumentException("Invalid port")
                parsed
            }

            if (scheme == "http" && !loopback) {
                throw IllegalArgumentException("Plain HTTP is only allowed for loopback addresses")
            }
            return SyncServerAddress("$scheme://$host:$port")
        }

        private fun isValidDnsHost(host: String): Boolean {
            val trimmed = if (host.endsWith(".")) host.dropLast(1) else host
            if (trimmed.length !in 1..MAX_DNS_LENGTH) return false
            return trimmed.split('.').all { label ->
                label.length in 1..MAX_LABEL_LENGTH &&
                    !label.startsWith('-') &&
                    !label.endsWith('-') &&
                    label.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }
            }
        }

        private fun parseIpv4(host: String): IntArray? {
            val parts = host.split('.')
            if (parts.size != 4) return null
            val out = IntArray(4)
            for (i in 0 until 4) {
                val value = parts[i].toIntOrNull() ?: return null
                if (value !in 0..255 || value.toString() != parts[i]) return null
                out[i] = value
            }
            return out
        }

        private fun isIpv6Loopback(groups: IntArray): Boolean {
            for (i in 0 until IPV6_GROUP_COUNT - 1) {
                if (groups[i] != 0) return false
            }
            return groups[IPV6_GROUP_COUNT - 1] == 1
        }

        private fun parseIpv6(literal: String): IntArray? {
            if (literal.isEmpty() || literal.indexOf('%') >= 0) return null
            val halves = literal.split("::")
            if (halves.size > 2) return null
            val compressed = halves.size == 2
            val left = parseIpv6Pieces(halves[0], allowDottedTail = !compressed) ?: return null
            val right = if (compressed) {
                parseIpv6Pieces(halves[1], allowDottedTail = true) ?: return null
            } else {
                IntArray(0)
            }
            val total = left.size + right.size
            if (compressed) {
                if (total >= IPV6_GROUP_COUNT) return null
                val out = IntArray(IPV6_GROUP_COUNT)
                left.copyInto(out, destinationOffset = 0)
                right.copyInto(out, destinationOffset = IPV6_GROUP_COUNT - right.size)
                return out
            }
            if (total != IPV6_GROUP_COUNT) return null
            return left
        }

        private fun parseIpv6Pieces(section: String, allowDottedTail: Boolean): IntArray? {
            if (section.isEmpty()) return IntArray(0)
            val parts = section.split(':')
            val groups = ArrayList<Int>(parts.size + 1)
            for (index in parts.indices) {
                val part = parts[index]
                if (part.isEmpty()) return null
                val isLast = index == parts.lastIndex
                if (part.indexOf('.') >= 0) {
                    if (!allowDottedTail || !isLast) return null
                    val ipv4 = parseIpv4(part) ?: return null
                    groups.add((ipv4[0] shl 8) or ipv4[1])
                    groups.add((ipv4[2] shl 8) or ipv4[3])
                } else {
                    if (part.length !in 1..IPV6_PIECE_MAX_HEX_DIGITS) return null
                    if (!part.all { it in '0'..'9' || it in 'a'..'f' }) return null
                    groups.add(part.toInt(16))
                }
            }
            return groups.toIntArray()
        }

        // WHATWG IPv6 serializer: the longest run of more than one zero group, the first on a tie.
        // A dotted IPv4 tail is parsed, then every group is written as hex, so the bytes match URL.hostname.
        private fun serializeIpv6(pieces: IntArray): String {
            var bestStart = -1
            var bestLength = 1
            var index = 0
            while (index < pieces.size) {
                if (pieces[index] == 0) {
                    val start = index
                    while (index < pieces.size && pieces[index] == 0) index++
                    val length = index - start
                    if (length > bestLength) {
                        bestStart = start
                        bestLength = length
                    }
                } else {
                    index++
                }
            }
            val out = StringBuilder()
            var skippingCompressedZeros = false
            for (pieceIndex in pieces.indices) {
                if (skippingCompressedZeros && pieces[pieceIndex] == 0) continue
                if (skippingCompressedZeros) skippingCompressedZeros = false
                if (pieceIndex == bestStart) {
                    out.append(if (pieceIndex == 0) "::" else ":")
                    skippingCompressedZeros = true
                    continue
                }
                out.append(pieces[pieceIndex].toString(16))
                if (pieceIndex != pieces.lastIndex) out.append(':')
            }
            return out.toString()
        }
    }
}
