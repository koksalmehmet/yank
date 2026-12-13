// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.util.Log
import com.thepatientzero.yank.BuildConfig
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** A link the app opens: from a QR code, a copied link or a shared one. */
sealed interface SyncLink {
    val serverAddress: String
}

/** `<server address>/pair#<code>`: the other device offers this phone a place in its account. */
data class SyncPairingLink(
    override val serverAddress: String,
    val pairingCode: String,
    /** The code is shown by a new device and meant for an existing device to scan. */
    val shownByNewDevice: Boolean,
) : SyncLink

/** `<server address>/invite#<payload>`: a single-use link that sets up the first device of a server. */
data class SyncInviteLink(
    override val serverAddress: String,
    val token: String,
    val webClientAddress: String?,
    val headers: List<SyncRequestHeader>,
    val networkHint: String? = null,
) : SyncLink

object SyncLinks {
    private const val TAG = "YankSyncLinks"
    private const val PAIR_PATH = "/pair"
    private const val INVITE_PATH = "/invite"
    private const val INVITE_VERSION = 1
    private const val LEGACY_PAIRING_PREFIX = "yank-pair:"
    private const val DEFAULT_HTTPS_SUFFIX = ":443"
    private const val DEFAULT_HTTP_SUFFIX = ":80"
    private val PRINTABLE_ASCII = '!'..'~'
    private val json = Json { ignoreUnknownKeys = true }

    /** The text the QR code and the copied link carry. The code stays after the `#`, so no server sees it. */
    fun pairingLink(serverAddress: String, pairingCode: String): String =
        "${shortAddress(serverAddress)}$PAIR_PATH#${pairingCode.replace("-", "")}"

    fun parse(raw: String): SyncLink? {
        val text = raw.trim()
        if (text.startsWith(LEGACY_PAIRING_PREFIX)) {
            val rest = text.removePrefix(LEGACY_PAIRING_PREFIX)
            val hash = rest.indexOf('#')
            return if (hash > 0) parsePairing(rest.substring(0, hash), rest.substring(hash + 1)) else null
        }
        val hash = text.indexOf('#')
        if (hash <= 0) return null
        val head = text.substring(0, hash)
        val fragment = text.substring(hash + 1)
        return when {
            head.endsWith(PAIR_PATH) -> parsePairing(head.removeSuffix(PAIR_PATH), fragment)
            head.endsWith(INVITE_PATH) -> parseInvite(head.removeSuffix(INVITE_PATH), fragment)
            else -> null
        }
    }

    private fun parsePairing(rawAddress: String, rawCode: String): SyncPairingLink? {
        if (rawCode.isEmpty() || rawCode.any { it.isWhitespace() || it == '-' }) return null
        return try {
            val address = SyncServerAddress.parse(rawAddress, allowEmulatorHost = BuildConfig.DEBUG).canonical
            if (!SyncNetwork.acceptsLink(address)) return null
            val (commitment, capability) = SyncCrypto.decodePairingCode(rawCode)
            SyncPairingLink(address, SyncCrypto.encodePairingCode(commitment, capability), SyncCrypto.isScannedCode(capability))
        } catch (error: IllegalArgumentException) {
            Log.d(TAG, "Rejected pairing link: ${error.message}")
            null
        } catch (error: SyncCryptoException) {
            Log.d(TAG, "Rejected pairing link: ${error.message}")
            null
        }
    }

    private fun parseInvite(rawAddress: String, fragment: String): SyncInviteLink? {
        return try {
            val address = SyncServerAddress.parse(rawAddress, allowEmulatorHost = BuildConfig.DEBUG).canonical
            if (!SyncNetwork.acceptsLink(address)) return null
            val payload = json.parseToJsonElement(String(SyncCrypto.base64UrlDecode(fragment), Charsets.UTF_8)).jsonObject
            if (payload["v"]?.jsonPrimitive?.intOrNull != INVITE_VERSION) return null
            val token = payload["t"]?.jsonPrimitive?.contentOrNull
            if (token.isNullOrEmpty() || !token.all { it in PRINTABLE_ASCII }) return null
            val web = payload["w"]?.takeIf { it !is JsonNull }?.jsonPrimitive?.contentOrNull
            val headers = (payload["h"] as? JsonObject)
                ?.map { (name, value) -> SyncRequestHeader(name, value.jsonPrimitive.content) }
                ?.sortedBy { it.name }
                .orEmpty()
            SyncRequestHeaders.validate(headers)
            val hint = payload["n"]?.let {
                val hint = (it as? JsonPrimitive)?.takeIf { value -> value.isString }?.content ?: return null
                if (!SyncNetwork.acceptsHint(address, hint)) return null
                hint
            }
            SyncInviteLink(address, token, web, headers, hint)
        } catch (_: IllegalArgumentException) {
            Log.d(TAG, "Rejected invite link")
            null
        } catch (_: SyncCryptoException) {
            Log.d(TAG, "Rejected invite link")
            null
        }
    }

    /** A canonical address keeps its port; a link drops the one its scheme implies. */
    private fun shortAddress(address: String): String = when {
        address.startsWith("https://") && address.endsWith(DEFAULT_HTTPS_SUFFIX) -> address.removeSuffix(DEFAULT_HTTPS_SUFFIX)
        address.startsWith("http://") && address.endsWith(DEFAULT_HTTP_SUFFIX) -> address.removeSuffix(DEFAULT_HTTP_SUFFIX)
        else -> address
    }
}
