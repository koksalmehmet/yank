// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import android.view.textclassifier.TextClassificationManager
import android.view.textclassifier.TextClassifier
import android.view.textclassifier.TextLanguage
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale
import java.util.concurrent.Executors

/** What read aloud is doing. */
sealed interface ReadAloudState {
    data object Idle : ReadAloudState
    data object Starting : ReadAloudState
    data class Speaking(val sentence: Int, val total: Int) : ReadAloudState
    data class Failed(val message: String) : ReadAloudState
}

/**
 * Reads a text aloud with the phone's own voice, one sentence at a time, split by the one rule every platform shares (see
 * [split]). The voice is the one for the language of the text, found on the phone; when the text's language is unclear or has
 * no voice installed, it is the phone's own language. [onSentence] is told each sentence's index as it starts and the number of sentences, and with the number of
 * sentences as the index when the text has been read to the end, so the place can be kept and picked up again later.
 */
class ReadAloud(context: Context, private val onSentence: (index: Int, total: Int) -> Unit) {
    private val mutableState = MutableStateFlow<ReadAloudState>(ReadAloudState.Idle)
    val state: StateFlow<ReadAloudState> = mutableState.asStateFlow()

    private var engine: TextToSpeech? = null
    private var ready = false
    private var failed: String? = null
    private var pending: Reading? = null
    private var request = 0
    private val classifier: TextClassifier? = context.getSystemService(TextClassificationManager::class.java)?.textClassifier
    private val detector = Executors.newSingleThreadExecutor()
    private var sentences: List<String> = emptyList()

    init {
        engine = TextToSpeech(context.applicationContext) { status -> onEngineReady(status) }
    }

    /** Starts at sentence [from] of [text]; a place at or past the last sentence starts again from the top. */
    @Synchronized
    fun play(text: String, from: Int) {
        val parts = split(text)
        if (parts.isEmpty()) return
        val start = if (from >= parts.size) 0 else from.coerceAtLeast(0)
        failed?.let {
            mutableState.value = ReadAloudState.Failed(it)
            return
        }
        mutableState.value = ReadAloudState.Starting
        val mine = ++request
        val sample = text.take(LANGUAGE_SAMPLE_CHARS)
        detector.execute { begin(mine, Reading(parts, start, detectLanguage(sample))) }
    }

    /** The language of [sample] by the phone's own text classifier, or null when it is unsure or cannot tell. Runs off the main thread. */
    private fun detectLanguage(sample: String): Locale? {
        val found = try {
            classifier?.detectLanguage(TextLanguage.Request.Builder(sample).build())
        } catch (error: RuntimeException) {
            Log.w(TAG, "The phone could not tell the language of the text: ${error.message}")
            null
        } ?: return null
        val best = (0 until found.localeHypothesisCount).map { found.getLocale(it) }.maxByOrNull { found.getConfidenceScore(it) }
        return best?.takeIf { found.getConfidenceScore(it) >= MIN_LANGUAGE_CONFIDENCE }?.toLocale()
    }

    /** Speaks [reading] once the language is known, unless the person stopped or started another reading meanwhile. */
    @Synchronized
    private fun begin(mine: Int, reading: Reading) {
        if (mine != request) return
        failed?.let {
            mutableState.value = ReadAloudState.Failed(it)
            return
        }
        if (!ready) {
            pending = reading
            return
        }
        speak(reading)
    }

    @Synchronized
    fun stop() {
        request++
        pending = null
        engine?.stop()
        if (mutableState.value !is ReadAloudState.Failed) mutableState.value = ReadAloudState.Idle
    }

    @Synchronized
    fun shutdown() {
        request++
        detector.shutdown()
        pending = null
        engine?.stop()
        engine?.shutdown()
        engine = null
        ready = false
    }

    @Synchronized
    private fun onEngineReady(status: Int) {
        if (status != TextToSpeech.SUCCESS) {
            fail("This phone has no speech engine to read with.")
            return
        }
        val tts = engine ?: return
        tts.setOnUtteranceProgressListener(
            object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) = progress(utteranceId, finished = false)

                override fun onDone(utteranceId: String?) = progress(utteranceId, finished = true)

                @Deprecated("Deprecated in the framework; the two-argument form below is used.")
                override fun onError(utteranceId: String?) = report("Reading aloud stopped.")

                override fun onError(utteranceId: String?, errorCode: Int) = report("Reading aloud stopped.")
            },
        )
        ready = true
        pending?.let {
            pending = null
            speak(it)
        }
    }

    private fun speak(reading: Reading) {
        val tts = engine ?: return
        val (parts, start, language) = reading
        sentences = parts
        tts.stop()
        val textVoice = language != null && tts.setLanguage(language) >= TextToSpeech.LANG_AVAILABLE
        if (!textVoice && tts.setLanguage(Locale.getDefault()) < TextToSpeech.LANG_AVAILABLE) {
            report("No voice for your language is installed. Add one in the phone's text-to-speech settings.")
            return
        }
        if (!useOnDeviceVoice(tts, language?.takeIf { textVoice } ?: Locale.getDefault())) {
            report("No on-device voice for this language is installed. Add one in the phone's text-to-speech settings.")
            return
        }
        for (index in start until parts.size) {
            val pieces = speakable(parts[index])
            pieces.forEachIndexed { piece, text ->
                tts.speak(text, TextToSpeech.QUEUE_ADD, null, utteranceId(index, piece, pieces.size))
            }
        }
        mutableState.value = ReadAloudState.Speaking(start, parts.size)
    }

    private fun useOnDeviceVoice(tts: TextToSpeech, locale: Locale): Boolean {
        val current = tts.voice
        if (current != null && !current.isNetworkConnectionRequired) return true
        val voices = tts.voices.orEmpty()
        if (current == null && voices.isEmpty()) return true
        val best = voices
            .filter { voice ->
                !voice.isNetworkConnectionRequired && voice.locale.language == locale.language &&
                    TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED !in voice.features.orEmpty()
            }
            .maxByOrNull { it.quality } ?: return false
        return tts.setVoice(best) == TextToSpeech.SUCCESS
    }

    private fun progress(utteranceId: String?, finished: Boolean) {
        val (index, piece, pieces) = utteranceId?.removePrefix(UTTERANCE_PREFIX)?.split('-')?.map { it.toIntOrNull() ?: return }
            ?.takeIf { it.size == UTTERANCE_FIELDS } ?: return
        val total = sentences.size
        if (finished && index == total - 1 && piece == pieces - 1) {
            mutableState.value = ReadAloudState.Idle
            onSentence(total, total)
        } else if (!finished && piece == 0) {
            mutableState.value = ReadAloudState.Speaking(index, total)
            onSentence(index, total)
        }
    }

    /** The engine cannot be used at all, so every later [play] shows the same message. */
    private fun fail(message: String) {
        failed = message
        pending = null
        report(message)
    }

    /** Shows [message] now; the engine still works, so the next [play] tries again. */
    private fun report(message: String) {
        Log.w(TAG, message)
        mutableState.value = ReadAloudState.Failed(message)
    }

    /** What to read: the sentences, the one to start at, and the language found in the text, if any. */
    private data class Reading(val sentences: List<String>, val start: Int, val language: Locale?)

    private fun utteranceId(index: Int, piece: Int, pieces: Int) = "$UTTERANCE_PREFIX$index-$piece-$pieces"

    companion object {
        private const val TAG = "YankReadAloud"
        private const val UTTERANCE_PREFIX = "yank-"
        private const val UTTERANCE_FIELDS = 3
        private const val LANGUAGE_SAMPLE_CHARS = 1_000
        private const val MIN_LANGUAGE_CONFIDENCE = 0.5f
        private const val ENDS = ".!?…"
        private const val CJK_ENDS = "。！？"
        private const val CLOSERS = "”’\"')]»」』）】〕》"
        private val BLANK_LINE = Regex("\n[ \t]*\n")

        /**
         * The sentences of [text], by the rule every platform shares so a reading position means the same sentence
         * everywhere: paragraphs are cut at blank lines and a single line break is a space; a sentence ends after one or more of
         * . ! ? … 。！？ and any closing marks when whitespace or the paragraph's end follows, or right away when the marks
         * include one of 。！？. Nothing else cuts.
         */
        fun split(text: String): List<String> =
            text.replace("\r\n", "\n").replace('\r', '\n').split(BLANK_LINE)
                .map { it.replace('\n', ' ').trim() }
                .filter { it.isNotEmpty() }
                .flatMap(::sentencesOf)

        private fun sentencesOf(paragraph: String): List<String> {
            val sentences = ArrayList<String>()
            var start = 0
            var at = 0
            fun end(stop: Int) {
                paragraph.substring(start, stop).trim().takeIf { it.isNotEmpty() }?.let { sentences += it }
                start = stop
            }
            while (at < paragraph.length) {
                val mark = paragraph[at]
                if (mark in ENDS || mark in CJK_ENDS) {
                    var after = at
                    var cjk = false
                    while (after < paragraph.length && (paragraph[after] in ENDS || paragraph[after] in CJK_ENDS)) {
                        cjk = cjk || paragraph[after] in CJK_ENDS
                        after++
                    }
                    while (after < paragraph.length && paragraph[after] in CLOSERS) after++
                    if (cjk || after == paragraph.length || paragraph[after].isWhitespace()) end(after)
                    at = after
                } else {
                    at += 1
                }
            }
            end(paragraph.length)
            return sentences
        }

        /** [sentence] in pieces the voice can take, cut at spaces; most sentences are one piece. Only for speaking. */
        private fun speakable(sentence: String): List<String> {
            val limit = TextToSpeech.getMaxSpeechInputLength()
            val pieces = ArrayList<String>()
            var rest = sentence
            while (rest.length > limit) {
                val space = rest.lastIndexOf(' ', limit)
                val cut = if (space > 0) space else limit
                pieces += rest.substring(0, cut).trim()
                rest = rest.substring(cut).trim()
            }
            if (rest.isNotEmpty()) pieces += rest
            return pieces
        }
    }
}
