// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/**
 * A speech model Yank can download, as docs/speech-models.json lists it. Each is pinned by repository revision, size and
 * SHA-256, so the file that is opened is exactly the one that was checked.
 */
data class SpeechModel(
    val id: String,
    val label: String,
    val note: String,
    /** The languages it hears, as the engine names them. Empty means English only. */
    val languages: List<String>,
    private val repository: String,
    private val revision: String,
    private val fileName: String,
    val sizeBytes: Long,
    val sha256: String,
    /** True for the model that tells speakers apart, false for one that turns speech into text. */
    val diarizes: Boolean,
) {
    val url: String get() = "https://huggingface.co/$repository/resolve/$revision/$fileName"
    val installedName: String get() = "$id-$sha256.gguf"
    val megabytes: Int get() = ((sizeBytes + 500_000L) / 1_000_000L).toInt()
}

/** The models this phone can use: the ones that hear speech, the one that labels speakers, and the default. */
class SpeechCatalog private constructor(
    val speechModels: List<SpeechModel>,
    val speaker: SpeechModel,
    private val default: SpeechModel,
) {
    val all: List<SpeechModel> get() = speechModels + speaker

    /** The model the settings name, or the default when the name is not one this phone knows. */
    fun byId(id: String?): SpeechModel = speechModels.firstOrNull { it.id == id } ?: default

    companion object {
        private const val ASSET = "speech-models.json"
        private const val MULTILINGUAL = "multilingual"
        private const val ROLE_DIARIZE = "diarize"
        private const val DIARIZE_NOTE = "Tells voices apart in meetings."
        private const val MULTILINGUAL_NOTE = "Hears many languages, or finds the language itself."
        private const val ENGLISH_NOTE = "English only."

        /** Reads the catalogue bundled in the app's assets. A file that does not have the expected shape stops the app. */
        fun load(context: Context): SpeechCatalog {
            val root = context.assets.open(ASSET).use { Json.parseToJsonElement(it.readBytes().decodeToString()).jsonObject }
            val phone = root.getValue("models").jsonArray.map { it.jsonObject }
                .filter { it.getValue("phone").jsonPrimitive.boolean }
                .map(::modelOf)
            val defaults = root.getValue("defaults").jsonObject
            val speaker = phone.first { it.id == defaults.getValue("diarize").jsonPrimitive.content && it.diarizes }
            val speech = phone.filter { !it.diarizes }
            return SpeechCatalog(speech, speaker, speech.first { it.id == defaults.getValue("phone").jsonPrimitive.content })
        }

        private fun modelOf(entry: JsonObject): SpeechModel {
            val diarizes = entry["role"]?.jsonPrimitive?.content == ROLE_DIARIZE
            val languages = when (val listed = entry.getValue("languages")) {
                is JsonArray -> listed.map { it.jsonPrimitive.content }.takeIf { it.size > 1 }.orEmpty()
                else -> if (listed.jsonPrimitive.content == MULTILINGUAL) WHISPER_LANGUAGES else emptyList()
            }
            return SpeechModel(
                id = entry.getValue("id").jsonPrimitive.content,
                label = entry.getValue("name").jsonPrimitive.content,
                note = when {
                    diarizes -> DIARIZE_NOTE
                    languages.isNotEmpty() -> MULTILINGUAL_NOTE
                    else -> ENGLISH_NOTE
                },
                languages = languages,
                repository = entry.getValue("repository").jsonPrimitive.content,
                revision = entry.getValue("revision").jsonPrimitive.content,
                fileName = entry.getValue("file").jsonPrimitive.content,
                sizeBytes = entry.getValue("bytes").jsonPrimitive.long,
                sha256 = entry.getValue("sha256").jsonPrimitive.content,
                diarizes = diarizes,
            )
        }
    }
}

/** The languages Whisper hears, as its own short codes. */
private val WHISPER_LANGUAGES = listOf(
    "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar", "sv", "it", "id", "hi", "fi", "vi", "he",
    "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no", "th", "ur", "hr", "bg", "lt", "la", "mi", "ml", "cy", "sk", "te", "fa",
    "lv", "bn", "sr", "az", "sl", "kn", "et", "mk", "br", "eu", "is", "hy", "ne", "mn", "bs", "kk", "sq", "sw", "gl", "mr", "pa",
    "si", "km", "sn", "yo", "so", "af", "oc", "ka", "be", "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo", "ht", "ps", "tk", "nn",
    "mt", "sa", "lb", "my", "bo", "tl", "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su",
)

/** Where a model download stands. */
sealed interface ModelState {
    data object Available : ModelState
    data object Ready : ModelState
    data class Loading(val percent: Int) : ModelState
    data class Failed(val message: String) : ModelState
}

/**
 * Downloads speech models once, when the person asks, and keeps them in the app's private storage. A download that breaks
 * off resumes from the part already held. The whole file is checked against its SHA-256 before it is used. This and the
 * page fetch for a saved link are the only times the speech feature uses the network.
 */
class SpeechModelStore(context: Context) {
    private val appContext = context.applicationContext
    private val directory: File get() = appContext.noBackupFilesDir
    val catalog: SpeechCatalog = SpeechCatalog.load(appContext)
    private val states = catalog.all.associateWith { MutableStateFlow<ModelState>(initialState(it)) }

    fun state(model: SpeechModel): StateFlow<ModelState> = requireNotNull(states[model]).asStateFlow()

    private fun file(model: SpeechModel) = File(directory, model.installedName)
    private fun part(model: SpeechModel) = File(directory, "${model.installedName}.part")

    private fun initialState(model: SpeechModel): ModelState =
        if (File(appContext.noBackupFilesDir, model.installedName).let { it.isFile && it.length() == model.sizeBytes }) {
            ModelState.Ready
        } else {
            ModelState.Available
        }

    /** The model's file when it is installed and its contents match the pinned SHA-256; a file that does not is deleted. */
    suspend fun verified(model: SpeechModel): File? = withContext(Dispatchers.IO) {
        val installed = file(model).takeIf { it.isFile && it.length() == model.sizeBytes } ?: return@withContext null
        if (hashOf(installed) == model.sha256) return@withContext installed
        installed.delete()
        requireNotNull(states[model]).value = ModelState.Available
        null
    }

    fun isInstalled(model: SpeechModel): Boolean = state(model).value is ModelState.Ready

    /** Whether the phone's network costs nothing per byte, as Android judges it. Null with no network. */
    fun unmetered(): Boolean? {
        val connectivity = appContext.getSystemService(ConnectivityManager::class.java) ?: return null
        val capabilities = connectivity.getNetworkCapabilities(connectivity.activeNetwork ?: return null) ?: return null
        return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) ||
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_TEMPORARILY_NOT_METERED)
    }

    /** Downloads [model]. Returns normally on success or failure; the state says which. */
    suspend fun download(model: SpeechModel) {
        val flow = requireNotNull(states[model])
        if (flow.value is ModelState.Loading) return
        flow.value = ModelState.Loading(0)
        try {
            withContext(Dispatchers.IO) { fetch(model, flow) }
            flow.value = if (verified(model) != null) ModelState.Ready else ModelState.Failed(CORRUPT_MESSAGE)
        } catch (cancelled: CancellationException) {
            flow.value = ModelState.Available
            throw cancelled
        } catch (error: IOException) {
            flow.value = ModelState.Failed(error.message ?: CONNECTION_MESSAGE)
        }
    }

    fun delete(model: SpeechModel) {
        file(model).delete()
        part(model).delete()
        requireNotNull(states[model]).value = ModelState.Available
    }

    private fun fetch(model: SpeechModel, flow: MutableStateFlow<ModelState>) {
        val target = part(model)
        directory.mkdirs()
        var have = target.takeIf { it.isFile }?.length() ?: 0L
        if (have > model.sizeBytes) {
            target.delete()
            have = 0L
        }
        if (have < model.sizeBytes) {
            val connection = URL(model.url).openConnection() as HttpURLConnection
            try {
                connection.connectTimeout = CONNECT_TIMEOUT_MS
                connection.readTimeout = READ_TIMEOUT_MS
                if (have > 0L) connection.setRequestProperty("Range", "bytes=$have-")
                val status = connection.responseCode
                val appending = status == HttpURLConnection.HTTP_PARTIAL && have > 0L
                if (status != HttpURLConnection.HTTP_OK && !appending) throw IOException("The model host answered $status.")
                var received = if (appending) have else 0L
                connection.inputStream.use { input ->
                    FileOutputStream(target, appending).use { output ->
                        val buffer = ByteArray(BUFFER_BYTES)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            output.write(buffer, 0, read)
                            received += read
                            // A host sending more than the model's size is wrong; the size check below throws the file away.
                            if (received > model.sizeBytes) break
                            flow.value = ModelState.Loading((received * PERCENT / model.sizeBytes).toInt().coerceIn(0, PERCENT_MAX))
                        }
                        output.fd.sync()
                    }
                }
            } finally {
                connection.disconnect()
            }
        }
        if (target.length() != model.sizeBytes || hashOf(target) != model.sha256) {
            target.delete()
            throw IOException(CORRUPT_MESSAGE)
        }
        if (!target.renameTo(file(model))) throw IOException("Could not save the model.")
    }

    private fun hashOf(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(BUFFER_BYTES)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private companion object {
        const val CONNECT_TIMEOUT_MS = 20_000
        const val READ_TIMEOUT_MS = 30_000
        const val BUFFER_BYTES = 64 * 1024
        const val PERCENT = 100L
        const val PERCENT_MAX = 99
        const val CORRUPT_MESSAGE = "The download did not match what was expected. Try again."
        const val CONNECTION_MESSAGE = "Could not reach the model host. Check your connection and try again."
    }
}
