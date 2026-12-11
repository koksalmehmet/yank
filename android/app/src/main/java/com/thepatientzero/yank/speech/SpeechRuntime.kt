// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import com.thepatientzero.yank.data.AiProvider
import com.thepatientzero.yank.data.AiProviderException
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.WritingStyle
import com.thepatientzero.yank.data.YankSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** Why speech could not be turned into text. */
sealed interface SpeechFailure {
    data object NotOnThisDevice : SpeechFailure
    data object NoModel : SpeechFailure
    data object OutOfMemory : SpeechFailure
    data object Unusable : SpeechFailure
    data object NothingHeard : SpeechFailure
    data class ProviderFailed(val message: String) : SpeechFailure
}

/** The result of turning speech into text. */
sealed interface SpeechResult {
    data class Text(val text: String, val heard: Heard, val fellBack: Boolean = false) : SpeechResult
    data class Failed(val reason: SpeechFailure) : SpeechResult
}

/**
 * Holds the chosen speech model in memory while it is in use and lets it go a little after, since a model takes memory
 * and a second or two to open. The audio stays on this phone, unless the person turned on their own provider for speech: then
 * it goes there, and this phone writes it down itself only when that fails and a model is installed.
 */
class SpeechRuntime(
    context: Context,
    private val settingsStore: SettingsStore,
    private val provider: AiProvider,
    val models: SpeechModelStore,
    private val scope: CoroutineScope,
) {
    private val appContext = context.applicationContext
    private val lock = Mutex()
    private var loadedModel: SpeechModel? = null
    private var transcriber: SpeechEngine.Transcriber? = null
    private var diarizer: SpeechEngine.Diarizer? = null
    private var releaseJob: Job? = null
    private val jobs = AtomicLong(0L)
    private val fallbackSaid = AtomicBoolean(false)

    @Volatile
    private var lastProviderProblem = ""

    /** Numbers a piece of work, so [abandon] can stop it. */
    fun newJob(): Long = jobs.incrementAndGet()

    /** Stops the work with this number. */
    fun abandon(job: Long) = SpeechEngine.abandon(job)

    /** The model this phone uses: the one the settings name, if it is installed, else any installed one. */
    fun chosenModel(settings: YankSettings = settingsStore.settings.value): SpeechModel? {
        val wanted = models.catalog.byId(settings.speechModel)
        return (listOf(wanted) + models.catalog.speechModels).firstOrNull { models.isInstalled(it) }
    }

    private fun providerOn(settings: YankSettings): Boolean = settings.useProviderForSpeech && provider.config.value.canTranscribe

    private fun localModel(settings: YankSettings): SpeechModel? = chosenModel(settings)?.takeIf { SpeechEngine.isAvailable }

    private fun missingLocal(): SpeechFailure = if (SpeechEngine.isAvailable) SpeechFailure.NoModel else SpeechFailure.NotOnThisDevice

    fun usesProvider(): Boolean = providerOn(settingsStore.settings.value)

    fun canTranscribe(): Boolean {
        val settings = settingsStore.settings.value
        return providerOn(settings) || localModel(settings) != null
    }

    /** Whether dictation can run now: speech can become text, and the microphone is allowed. */
    fun isReady(): Boolean = canTranscribe() && hasMicrophonePermission(appContext)

    fun fallbackNotice(): String? =
        if (fallbackSaid.compareAndSet(false, true)) "$lastProviderProblem This phone wrote it down instead." else null

    /** Turns [samples] into cleaned text. [packageName] picks the writing style the person set for that app. */
    suspend fun dictate(samples: FloatArray, count: Int, job: Long, packageName: String?): SpeechResult {
        val settings = settingsStore.settings.value
        return when (val heard = transcribe(samples, count, job, settings)) {
            is Outcome.Failed -> SpeechResult.Failed(heard.reason)
            is Outcome.Done -> {
                val style = settings.ownAppStyles.firstOrNull { it.app == packageName }?.style
                val language = settings.speechLanguage
                // "Detect it" is English only for a model that hears nothing else; a multilingual one may have heard German.
                val onDevice = heard.model
                val english = language.startsWith("en") ||
                    (onDevice != null && language == YankSettings.SPEECH_LANGUAGE_AUTO && onDevice.languages.isEmpty())
                val text = SpokenCleanup.clean(heard.heard.text, settings.replacements, style ?: WritingStyle.FORMAL, english)
                if (text.isEmpty()) SpeechResult.Failed(SpeechFailure.NothingHeard) else SpeechResult.Text(text, heard.heard, heard.fellBack)
            }
        }
    }

    private sealed interface Outcome {
        data class Done(val heard: Heard, val model: SpeechModel?, val fellBack: Boolean) : Outcome
        data class Failed(val reason: SpeechFailure) : Outcome
    }

    private sealed interface Remote {
        data class Text(val heard: Heard) : Remote
        data class Failed(val message: String) : Remote
    }

    private suspend fun transcribe(samples: FloatArray, count: Int, job: Long, settings: YankSettings): Outcome {
        var fellBack = false
        if (providerOn(settings)) {
            when (val remote = transcribeWithProvider(samples, count, settings)) {
                is Remote.Text -> {
                    fallbackSaid.set(false)
                    return Outcome.Done(remote.heard, null, fellBack = false)
                }
                is Remote.Failed -> {
                    if (localModel(settings) == null) return Outcome.Failed(SpeechFailure.ProviderFailed(remote.message))
                    lastProviderProblem = remote.message
                    fellBack = true
                }
            }
        }
        val model = localModel(settings) ?: return Outcome.Failed(missingLocal())
        return transcribeOnDevice(model, samples, count, job, settings, fellBack)
    }

    private suspend fun transcribeWithProvider(samples: FloatArray, count: Int, settings: YankSettings): Remote {
        val wav = withContext(Dispatchers.Default) { WavFile.encode(samples, count) }
        val language = settings.speechLanguage.takeIf { it != YankSettings.SPEECH_LANGUAGE_AUTO }
        return try {
            val transcript = provider.transcribe(wav, language, settings.vocabulary.map { it.term })
            val timed = transcript.words.map { HeardWord(it.startMs, it.endMs, it.text) }
            Remote.Text(Heard(transcript.text, timed.ifEmpty { wordsOf(transcript.text, count) }))
        } catch (error: AiProviderException) {
            Remote.Failed(error.message.orEmpty())
        }
    }

    private fun wordsOf(text: String, count: Int): List<HeardWord> {
        val words = text.split(WHITESPACE).filter { it.isNotEmpty() }
        if (words.isEmpty()) return emptyList()
        val durationMs = count.toLong() * MS_PER_SECOND / SPEECH_SAMPLE_RATE
        return words.mapIndexed { index, word ->
            HeardWord(durationMs * index / words.size, durationMs * (index + 1) / words.size, word)
        }
    }

    private suspend fun transcribeOnDevice(
        model: SpeechModel,
        samples: FloatArray,
        count: Int,
        job: Long,
        settings: YankSettings,
        fellBack: Boolean,
    ): Outcome = lock.withLock {
        withContext(Dispatchers.Default) {
            val open = when (val opened = openTranscriber(model)) {
                is Opened.Ready -> opened.transcriber
                is Opened.Not -> return@withContext Outcome.Failed(opened.reason)
            }
            val language = languageFor(model, settings.speechLanguage)
            val terms = settings.vocabulary.map { EngineTerm(it.term, it.soundsLike) }
            val heard = transcribeInPieces(open, samples, count, language, terms, job)
            scheduleRelease()
            if (heard == null) Outcome.Failed(SpeechFailure.Unusable) else Outcome.Done(heard, model, fellBack)
        }
    }

    /**
     * The language to tell the engine. An English-only model always gets "en". Any other model gets the setting cut to its
     * primary subtag ("en-US" becomes "en"), but only when the model lists that language; otherwise it finds the language itself.
     */
    private fun languageFor(model: SpeechModel, setting: String): String? {
        if (model.languages.isEmpty()) return ENGLISH
        if (setting == YankSettings.SPEECH_LANGUAGE_AUTO) return null
        return setting.substringBefore('-').lowercase(Locale.ROOT).takeIf { it in model.languages }
    }

    /**
     * The engine takes about half a minute of speech at a time, so a longer stretch is cut at quiet moments and the pieces are
     * joined. Null when a piece failed.
     */
    private fun transcribeInPieces(
        engine: SpeechEngine.Transcriber,
        samples: FloatArray,
        count: Int,
        language: String?,
        terms: List<EngineTerm>,
        job: Long,
    ): Heard? {
        val pieceSamples = PcmFile.PIECE_SECONDS * SPEECH_SAMPLE_RATE
        if (count <= pieceSamples) return engine.transcribe(samples, count, language, terms, job)
        val texts = mutableListOf<String>()
        val words = mutableListOf<HeardWord>()
        var start = 0
        while (start < count) {
            val piece = minOf(count - start, pieceSamples)
            val chunk = samples.copyOfRange(start, start + piece)
            val isLast = start + piece >= count
            val used = if (isLast) piece else PcmFile.quietCut(chunk)
            val heard = engine.transcribe(chunk, used, language, terms, job)
            if (heard == null) {
                // A model can refuse a last piece that is too short to hold a frame; that piece is left out, not the whole text.
                if (isLast && used < MIN_TAIL_SAMPLES) break
                return null
            }
            if (heard.text.isNotBlank()) texts += heard.text.trim()
            val offsetMs = start.toLong() * MS_PER_SECOND / SPEECH_SAMPLE_RATE
            heard.words.mapTo(words) { it.copy(startMs = it.startMs + offsetMs, endMs = it.endMs + offsetMs) }
            start += used
        }
        return Heard(texts.joinToString(" "), words)
    }

    private sealed interface Opened {
        data class Ready(val transcriber: SpeechEngine.Transcriber) : Opened
        data class Not(val reason: SpeechFailure) : Opened
    }

    private suspend fun openTranscriber(model: SpeechModel): Opened {
        transcriber?.takeIf { loadedModel == model }?.let { return Opened.Ready(it) }
        transcriber?.close()
        transcriber = null
        val file = models.verified(model) ?: return Opened.Not(SpeechFailure.NoModel)
        val opened = SpeechEngine.open(file)
        val engine = opened.getOrNull()
        if (engine == null) {
            val reason = when ((opened.exceptionOrNull() as? SpeechEngine.OpenException)?.failure) {
                SpeechEngine.OpenFailure.NotOnThisDevice -> SpeechFailure.NotOnThisDevice
                SpeechEngine.OpenFailure.OutOfMemory -> SpeechFailure.OutOfMemory
                else -> SpeechFailure.Unusable
            }
            return Opened.Not(reason)
        }
        transcriber = engine
        loadedModel = model
        return Opened.Ready(engine)
    }

    /** Who spoke when in a recording, or null when the speaker model is not installed or the run failed. */
    suspend fun speakerTurns(recording: PcmFile, job: Long): List<SpeakerTurn>? = lock.withLock {
        withContext(Dispatchers.Default) {
            val opened = diarizer ?: run {
                val file = models.verified(models.catalog.speaker) ?: return@withContext null
                SpeechEngine.openDiarizer(file).getOrNull()?.also { diarizer = it }
            } ?: return@withContext null
            val turns = opened.turns(recording.file, job)
            scheduleRelease()
            turns
        }
    }

    /**
     * Transcribes the piece of [recording] that starts at sample [start] and ends at a quiet moment, with word times in the
     * whole recording. A piece is at most [pieceSeconds] long. While the recording is still growing ([ended] false) the piece
     * is always a full one and never the tail; once it has ended, the last piece runs to the end.
     */
    suspend fun transcribePiece(
        recording: PcmFile,
        start: Long,
        ended: Boolean,
        job: Long,
        pieceSeconds: Int = PcmFile.PIECE_SECONDS,
    ): PieceResult {
        val settings = settingsStore.settings.value
        if (!providerOn(settings) && localModel(settings) == null) return PieceResult.Failed(missingLocal())
        val chunk = withContext(Dispatchers.IO) { recording.read(start, pieceSeconds * SPEECH_SAMPLE_RATE) }
        if (chunk.isEmpty()) return PieceResult.Done(emptyList(), 0)
        val isLast = ended && start + chunk.size >= recording.sampleCount
        val used = if (isLast) chunk.size else PcmFile.quietCut(chunk)
        return when (val result = transcribe(chunk, used, job, settings)) {
            is Outcome.Failed ->
                // A model can refuse a last piece that is too short to hold a frame; it counts as silence, not as a failure.
                if (isLast && used < MIN_TAIL_SAMPLES && (result.reason == SpeechFailure.Unusable || result.reason is SpeechFailure.ProviderFailed)) {
                    PieceResult.Done(emptyList(), used)
                } else {
                    PieceResult.Failed(result.reason)
                }
            is Outcome.Done -> {
                val offsetMs = start * MS_PER_SECOND / SPEECH_SAMPLE_RATE
                PieceResult.Done(
                    result.heard.words.map { it.copy(startMs = it.startMs + offsetMs, endMs = it.endMs + offsetMs) },
                    used,
                    result.fellBack,
                )
            }
        }
    }

    /** What [transcribePiece] made: the words, and how many samples the piece covered. */
    sealed interface PieceResult {
        data class Done(val words: List<HeardWord>, val samples: Int, val fellBack: Boolean = false) : PieceResult
        data class Failed(val reason: SpeechFailure) : PieceResult
    }

    /**
     * Transcribes a finished recording a piece at a time from sample [from], and joins the words with times in the whole
     * recording. [onProgress] is told how much is done, from 0 to 1.
     */
    suspend fun transcribeRecording(recording: PcmFile, job: Long, from: Long = 0L, onProgress: (Float) -> Unit): LongResult {
        val total = recording.sampleCount
        val words = mutableListOf<HeardWord>()
        var fellBack = false
        var start = from
        while (start < total) {
            when (val piece = transcribePiece(recording, start, ended = true, job = job)) {
                is PieceResult.Failed -> return LongResult.Failed(piece.reason)
                is PieceResult.Done -> {
                    if (piece.samples == 0) break
                    words += piece.words
                    if (piece.fellBack) fellBack = true
                    start += piece.samples
                }
            }
            onProgress(start.toFloat() / total)
        }
        return LongResult.Done(words, fellBack)
    }

    sealed interface LongResult {
        data class Done(val words: List<HeardWord>, val fellBack: Boolean = false) : LongResult
        data class Failed(val reason: SpeechFailure) : LongResult
    }

    private fun scheduleRelease() {
        releaseJob?.cancel()
        releaseJob = scope.launch {
            delay(KEEP_LOADED_MS)
            release()
        }
    }

    /** Lets go of the models held in memory. */
    suspend fun release() = lock.withLock {
        transcriber?.close()
        transcriber = null
        loadedModel = null
        diarizer?.close()
        diarizer = null
    }

    private companion object {
        const val KEEP_LOADED_MS = 90_000L
        const val MS_PER_SECOND = 1000L
        const val ENGLISH = "en"
        val WHITESPACE = Regex("\\s+")
        /** A last piece shorter than half a second. */
        const val MIN_TAIL_SAMPLES = SPEECH_SAMPLE_RATE / 2
    }
}
