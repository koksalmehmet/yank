// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.data

import android.content.Context
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** A provider setting the person must fix, or a failed request; the message is meant to be shown as it is. */
class AiProviderException(message: String, val status: Int = 0) : Exception(message)

/** One word of a provider's transcript with the time it was spoken, in milliseconds from the start of the audio. */
data class ProviderWord(val startMs: Long, val endMs: Long, val text: String)

/** What a provider heard: the text, and the word times when the provider sent them (empty when it did not). */
data class ProviderTranscript(val text: String, val words: List<ProviderWord>)

/** Where the person's own service listens: [base] has no trailing slash, and [host] is what is shown beside anything sent. */
data class AiEndpoint(val base: String, val host: String)

/** The address and model names of the person's own service. All stay on this phone and never sync. */
data class AiProviderConfig(val address: String = "", val model: String = "", val speechModel: String = "") {
    val endpoint: AiEndpoint? get() = AiProvider.parseAddress(address)

    val canTranscribe: Boolean get() = endpoint != null

    /** True when a request can be made: a usable address and a model name. */
    val isReady: Boolean get() = endpoint != null && model.isNotBlank()
}

/**
 * The person's own OpenAI-compatible service, used only for what they choose to send it. The address and model name stay on
 * this phone, and the API key is kept sealed in the same vault as the sync keys. Nothing here syncs.
 */
class AiProvider(context: Context, private val vault: SyncSeedVault) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val mutableConfig = MutableStateFlow(
        AiProviderConfig(
            prefs.getString(KEY_ADDRESS, "").orEmpty(),
            prefs.getString(KEY_MODEL, "").orEmpty(),
            prefs.getString(KEY_SPEECH_MODEL, "").orEmpty(),
        ),
    )
    val config: StateFlow<AiProviderConfig> = mutableConfig.asStateFlow()

    @Volatile
    private var apiKey = vault.loadSecret(SECRET_NAME)

    private val plainSpeechBases: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** The key kept now, for showing in the settings form. */
    val key: String get() = apiKey

    /** Keeps the settings. Throws [AiProviderException] with the words to show when one cannot be used. */
    fun save(address: String, model: String, speechModel: String, key: String) {
        val trimmedAddress = address.trim()
        if (trimmedAddress.isNotEmpty() && parseAddress(trimmedAddress) == null) throw AiProviderException("Use an https address, or http for this phone.")
        val trimmedKey = key.trim()
        if (!trimmedKey.all { it.code in KEY_CHARACTERS }) throw AiProviderException("Enter an API key without spaces or line breaks.")
        val trimmedModel = model.trim()
        val trimmedSpeechModel = speechModel.trim()
        prefs.edit()
            .putString(KEY_ADDRESS, trimmedAddress)
            .putString(KEY_MODEL, trimmedModel)
            .putString(KEY_SPEECH_MODEL, trimmedSpeechModel)
            .apply()
        vault.saveSecret(SECRET_NAME, trimmedKey)
        apiKey = trimmedKey
        mutableConfig.value = AiProviderConfig(trimmedAddress, trimmedModel, trimmedSpeechModel)
    }

    /** One chat answer. The messages go to the service the person set up, and nowhere else. */
    suspend fun complete(system: String, user: String): String = withContext(Dispatchers.IO) {
        val current = mutableConfig.value
        val endpoint = current.endpoint ?: throw AiProviderException("Add your provider address in Settings.")
        if (current.model.isBlank()) throw AiProviderException("Add a model name in Settings.")
        val body = JsonObject(
            mapOf(
                "model" to JsonPrimitive(current.model),
                "stream" to JsonPrimitive(false),
                "messages" to JsonArray(listOf(message("system", system), message("user", user))),
            ),
        ).toString()
        val reply = post("${endpoint.base}/chat/completions", endpoint, "application/json", body.toByteArray(Charsets.UTF_8), CHAT_TIMEOUT_MS, null)
        contentOf(reply)?.takeIf { it.isNotBlank() }?.trim() ?: throw AiProviderException("${endpoint.host} sent an empty answer.")
    }

    suspend fun transcribe(wav: ByteArray, language: String?, vocabulary: List<String>): ProviderTranscript {
        val current = mutableConfig.value
        val endpoint = current.endpoint ?: throw AiProviderException("Add your provider address in Settings.")
        val boundary = "yank-" + UUID.randomUUID().toString().replace("-", "")
        val timestamps = endpoint.base !in plainSpeechBases
        val body = withContext(Dispatchers.Default) { multipartBody(boundary, wav, current.speechModel, language, vocabulary, timestamps) }
        val reply = try {
            sendSpeech(endpoint, boundary, body)
        } catch (error: AiProviderException) {
            if (!timestamps || error.status != HTTP_BAD_REQUEST) throw error
            plainSpeechBases.add(endpoint.base)
            val plain = withContext(Dispatchers.Default) { multipartBody(boundary, wav, current.speechModel, language, vocabulary, false) }
            sendSpeech(endpoint, boundary, plain)
        }
        return transcriptOf(reply) ?: throw AiProviderException("${endpoint.host} sent no text.")
    }

    private suspend fun sendSpeech(endpoint: AiEndpoint, boundary: String, body: ByteArray): String {
        val request = Request()
        return coroutineScope {
            val work = async(Dispatchers.IO) {
                post("${endpoint.base}/audio/transcriptions", endpoint, "multipart/form-data; boundary=$boundary", body, SPEECH_TIMEOUT_MS, request)
            }
            try {
                work.await()
            } catch (cancelled: CancellationException) {
                request.cancel()
                throw cancelled
            }
        }
    }

    private fun multipartBody(boundary: String, wav: ByteArray, speechModel: String, language: String?, vocabulary: List<String>, timestamps: Boolean): ByteArray =
        ByteArrayOutputStream(wav.size + MULTIPART_OVERHEAD_BYTES).apply {
            addField(boundary, "model", speechModel.ifBlank { DEFAULT_SPEECH_MODEL })
            addField(boundary, "response_format", if (timestamps) "verbose_json" else "json")
            if (timestamps) addField(boundary, "timestamp_granularities[]", "word")
            language?.let { addField(boundary, "language", it.substringBefore('-').lowercase(Locale.ROOT)) }
            if (vocabulary.isNotEmpty()) addField(boundary, "prompt", vocabulary.joinToString(", "))
            write("--$boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".toByteArray(Charsets.UTF_8))
            write(wav)
            write("\r\n--$boundary--\r\n".toByteArray(Charsets.UTF_8))
        }.toByteArray()

    private class Request {
        @Volatile
        private var connection: HttpURLConnection? = null

        @Volatile
        private var cancelled = false

        fun attach(opened: HttpURLConnection) {
            connection = opened
            if (cancelled) opened.disconnect()
        }

        fun cancel() {
            cancelled = true
            connection?.disconnect()
        }

        val isCancelled: Boolean get() = cancelled
    }

    private fun ByteArrayOutputStream.addField(boundary: String, name: String, value: String) {
        write("--$boundary\r\nContent-Disposition: form-data; name=\"$name\"\r\n\r\n$value\r\n".toByteArray(Charsets.UTF_8))
    }

    private fun post(url: String, endpoint: AiEndpoint, contentType: String, body: ByteArray, readTimeoutMs: Int, request: Request?): String {
        val connection = try {
            (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                doOutput = true
                instanceFollowRedirects = false
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = readTimeoutMs
                setFixedLengthStreamingMode(body.size)
                setRequestProperty("Content-Type", contentType)
                if (apiKey.isNotEmpty()) setRequestProperty("Authorization", "Bearer $apiKey")
            }
        } catch (error: IOException) {
            Log.w(TAG, "The provider address could not be opened: ${error.message}")
            throw AiProviderException("Could not reach ${endpoint.host}.")
        }
        request?.attach(connection)
        try {
            val status = try {
                connection.outputStream.use { it.write(body) }
                connection.responseCode
            } catch (error: IOException) {
                if (request?.isCancelled == true) throw CancellationException("The request was cancelled.")
                Log.w(TAG, "The provider could not be reached: ${error.message}")
                throw AiProviderException("Could not reach ${endpoint.host}.")
            }
            if (status == HTTP_UNAUTHORIZED || status == HTTP_FORBIDDEN) {
                throw AiProviderException("${endpoint.host} did not accept the API key.")
            }
            if (status !in HTTP_OK_RANGE) throw AiProviderException("${endpoint.host} could not answer ($status).", status)
            return try {
                connection.inputStream.use { it.readBytes() }.toString(Charsets.UTF_8)
            } catch (error: IOException) {
                if (request?.isCancelled == true) throw CancellationException("The request was cancelled.")
                Log.w(TAG, "The provider's answer could not be read: ${error.message}")
                throw AiProviderException("Could not read the answer of ${endpoint.host}.")
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun message(role: String, content: String) = JsonObject(mapOf("role" to JsonPrimitive(role), "content" to JsonPrimitive(content)))

    private fun contentOf(reply: String): String? = runCatching {
        Json.parseToJsonElement(reply).jsonObject["choices"]?.jsonArray?.firstOrNull()?.jsonObject
            ?.get("message")?.jsonObject?.get("content")?.jsonPrimitive?.contentOrNull
    }.getOrNull()

    private fun transcriptOf(reply: String): ProviderTranscript? = runCatching {
        val root = Json.parseToJsonElement(reply).jsonObject
        val text = root["text"]?.jsonPrimitive?.contentOrNull?.trim() ?: return@runCatching null
        val words = root["words"]?.jsonArray.orEmpty().mapNotNull { element ->
            val entry = element.jsonObject
            val word = entry["word"]?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            val start = entry["start"]?.jsonPrimitive?.doubleOrNull ?: return@mapNotNull null
            val end = entry["end"]?.jsonPrimitive?.doubleOrNull ?: return@mapNotNull null
            ProviderWord((start * MS_PER_SECOND).toLong(), (end * MS_PER_SECOND).toLong(), word)
        }
        ProviderTranscript(text, words)
    }.getOrNull()

    companion object {
        const val DEFAULT_SPEECH_MODEL = "whisper-1"
        private const val TAG = "YankAiProvider"
        private const val PREFS_NAME = "yank_ai_provider"
        private const val KEY_ADDRESS = "address"
        private const val KEY_MODEL = "model"
        private const val KEY_SPEECH_MODEL = "speech_model"
        private const val SECRET_NAME = "ai_provider_key"
        private const val MAX_PORT = 65_535
        private const val CONNECT_TIMEOUT_MS = 15_000
        private const val CHAT_TIMEOUT_MS = 120_000
        private const val SPEECH_TIMEOUT_MS = 120_000
        private const val MULTIPART_OVERHEAD_BYTES = 1_024
        private const val MS_PER_SECOND = 1_000
        private const val HTTP_UNAUTHORIZED = 401
        private const val HTTP_BAD_REQUEST = 400
        private const val HTTP_FORBIDDEN = 403
        private val HTTP_OK_RANGE = 200..299
        private val KEY_CHARACTERS = 0x21..0x7E
        private val LOOPBACK_HOSTS = setOf("localhost", "127.0.0.1", "[::1]")

        /**
         * The address of the person's own service, or null when it cannot be used: https, or http only to this phone itself;
         * no login, query or fragment.
         */
        fun parseAddress(address: String): AiEndpoint? {
            val uri = runCatching { URI(address.trim()) }.getOrNull() ?: return null
            val host = uri.host
            val scheme = uri.scheme?.lowercase()
            if (host.isNullOrEmpty() || !(scheme == "https" || (scheme == "http" && host in LOOPBACK_HOSTS))) return null
            if (uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null || uri.port > MAX_PORT) return null
            val authority = if (uri.port == -1) host else "$host:${uri.port}"
            return AiEndpoint(base = "$scheme://$authority${uri.rawPath.orEmpty().trimEnd('/')}", host = authority)
        }
    }
}
