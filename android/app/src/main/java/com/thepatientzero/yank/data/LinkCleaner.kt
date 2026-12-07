// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import java.net.URI
import java.net.URISyntaxException
import java.net.URLDecoder
import java.util.Locale

/**
 * Copies a link without its tracking parameters, by the rules of `docs/link-cleaning.json` (the copy in this app's
 * assets). It applies to a clip that is one http or https address and nothing else, unwraps redirect links from known
 * hosts first, and leaves every other text alone.
 */
class LinkCleaner private constructor(private val rules: Rules) {
    private class HostNames(val hosts: Set<String>, val names: Set<String>, val prefixes: List<String>)

    private class Wrapper(val hosts: Set<String>, val pathPrefix: String, val parameters: List<String>)

    private class Rules(
        val names: Set<String>,
        val prefixes: List<String>,
        val hostNames: List<HostNames>,
        val wrappers: List<Wrapper>,
    )

    /** The address to copy for [text], or [text] itself when it is not a link or has nothing to remove. */
    fun clean(text: String): String {
        val trimmed = text.trim()
        if (trimmed.any { it.isWhitespace() } || !isWebAddress(trimmed)) return text
        var address = trimmed
        for (unwrap in 0 until MAX_UNWRAPS) {
            address = unwrapped(address) ?: break
        }
        return stripped(address)
    }

    private fun isWebAddress(address: String): Boolean {
        val parsed = parse(address) ?: return false
        return parsed.scheme.equals("http", ignoreCase = true) || parsed.scheme.equals("https", ignoreCase = true)
    }

    private fun parse(address: String): URI? = try {
        URI(address).takeIf { it.isAbsolute && !it.host.isNullOrEmpty() }
    } catch (_: URISyntaxException) {
        null
    }

    /** The address a wrapper link points at, or null when [address] is not one. */
    private fun unwrapped(address: String): String? {
        val parsed = parse(address) ?: return null
        val host = parsed.host.lowercase(Locale.ROOT)
        val path = parsed.rawPath.orEmpty()
        val query = queryOf(address)
        for (wrapper in rules.wrappers) {
            if (!matchesHost(host, wrapper.hosts) || !path.startsWith(wrapper.pathPrefix)) continue
            val target = wrapper.parameters.firstNotNullOfOrNull { name ->
                query.firstOrNull { decode(it.substringBefore('=')) == name }?.let { decode(it.substringAfter('=', "")) }
            } ?: continue
            if (isWebAddress(target)) return target
        }
        return null
    }

    /** [address] without the parameters that only track. The rest keep their order and their encoding. */
    private fun stripped(address: String): String {
        val parsed = parse(address) ?: return address
        val host = parsed.host.lowercase(Locale.ROOT)
        val hostRules = rules.hostNames.filter { matchesHost(host, it.hosts) }
        val fragmentAt = address.indexOf('#')
        val beforeFragment = if (fragmentAt >= 0) address.substring(0, fragmentAt) else address
        val fragment = if (fragmentAt >= 0) address.substring(fragmentAt) else ""
        val queryAt = beforeFragment.indexOf('?')
        if (queryAt < 0) return address
        val base = beforeFragment.substring(0, queryAt)
        val kept = beforeFragment.substring(queryAt + 1).split('&').filter { part ->
            part.isNotEmpty() && !tracks(decode(part.substringBefore('=')).lowercase(Locale.ROOT), hostRules)
        }
        return base + (if (kept.isEmpty()) "" else "?" + kept.joinToString("&")) + fragment
    }

    private fun tracks(name: String, hostRules: List<HostNames>): Boolean =
        name in rules.names || rules.prefixes.any { name.startsWith(it) } ||
            hostRules.any { entry -> name in entry.names || entry.prefixes.any { name.startsWith(it) } }

    private fun matchesHost(host: String, listed: Set<String>): Boolean =
        listed.any { host == it || host.endsWith(".$it") }

    private fun queryOf(address: String): List<String> {
        val beforeFragment = address.substringBefore('#')
        if ('?' !in beforeFragment) return emptyList()
        return beforeFragment.substringAfter('?').split('&').filter { it.isNotEmpty() }
    }

    private fun decode(value: String): String = try {
        URLDecoder.decode(value, Charsets.UTF_8.name())
    } catch (_: IllegalArgumentException) {
        value
    }

    companion object {
        private const val ASSET_NAME = "link-cleaning.json"
        private const val MAX_UNWRAPS = 5

        /** Reads the rules from the app's assets. Names are compared in lower case, as the rules say. */
        fun load(context: Context): LinkCleaner {
            val text = context.assets.open(ASSET_NAME).use { String(it.readBytes(), Charsets.UTF_8) }
            val root = Json.parseToJsonElement(text).jsonObject
            val all = root.getValue("parameters").jsonObject.getValue("all").jsonObject
            val hostEntries = root.getValue("parameters").jsonObject.getValue("hosts").jsonArray.map { entry ->
                val obj = entry.jsonObject
                HostNames(
                    hosts = strings(obj["hosts"]).map { it.lowercase(Locale.ROOT) }.toSet(),
                    names = strings(obj["names"]).map { it.lowercase(Locale.ROOT) }.toSet(),
                    prefixes = strings(obj["prefixes"]).map { it.lowercase(Locale.ROOT) },
                )
            }
            val wrappers = root.getValue("wrappers").jsonArray.map { entry ->
                val obj = entry.jsonObject
                Wrapper(
                    hosts = strings(obj["hosts"]).map { it.lowercase(Locale.ROOT) }.toSet(),
                    pathPrefix = (obj["pathPrefix"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
                    parameters = strings(obj["parameters"]),
                )
            }
            return LinkCleaner(
                Rules(
                    names = strings(all["names"]).map { it.lowercase(Locale.ROOT) }.toSet(),
                    prefixes = strings(all["prefixes"]).map { it.lowercase(Locale.ROOT) },
                    hostNames = hostEntries,
                    wrappers = wrappers,
                ),
            )
        }

        private fun strings(element: JsonElement?): List<String> =
            (element as? JsonArray).orEmpty().mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
    }
}
