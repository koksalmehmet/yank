// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale

/** What read aloud is doing. */
sealed interface ReadAloudState {
    data object Idle : ReadAloudState
    data object Starting : ReadAloudState
    data class Speaking(val sentence: Int, val total: Int) : ReadAloudState
    data class Failed(val message: String) : ReadAloudState
}

/**
 * Reads a text aloud with the phone's own voice, one sentence at a time. [onSentence] is told each sentence as it starts, and
 * with 0 when the text has been read to the end, so the place can be kept and picked up again later.
 */
class ReadAloud(context: Context, private val onSentence: (Int) -> Unit) {
    private val mutableState = MutableStateFlow<ReadAloudState>(ReadAloudState.Idle)
    val state: StateFlow<ReadAloudState> = mutableState.asStateFlow()

    private var engine: TextToSpeech? = null
    private var ready = false
    private var failed: String? = null
    private var pending: Pair<List<String>, Int>? = null
    private var sentences: List<String> = emptyList()

    init {
        engine = TextToSpeech(context.applicationContext) { status -> onEngineReady(status) }
    }

    /** Starts at sentence [from] of [text]. */
    @Synchronized
    fun play(text: String, from: Int) {
        val parts = split(text)
        if (parts.isEmpty()) return
        val start = from.coerceIn(0, parts.lastIndex)
        failed?.let {
            mutableState.value = ReadAloudState.Failed(it)
            return
        }
        if (!ready) {
            pending = parts to start
            mutableState.value = ReadAloudState.Starting
            return
        }
        speak(parts, start)
    }

    @Synchronized
    fun stop() {
        pending = null
        engine?.stop()
        if (mutableState.value !is ReadAloudState.Failed) mutableState.value = ReadAloudState.Idle
    }

    @Synchronized
    fun shutdown() {
        pending = null
        engine?.stop()
        engine?.shutdown()
        engine = null
        ready = false
    }

    @Synchronized
    private fun onEngineReady(status: Int) {
        val tts = engine ?: return
        if (status != TextToSpeech.SUCCESS) {
            fail("This phone has no speech engine to read with.")
            return
        }
        val language = tts.setLanguage(Locale.getDefault())
        if (language == TextToSpeech.LANG_MISSING_DATA || language == TextToSpeech.LANG_NOT_SUPPORTED) {
            fail("No voice for your language is installed. Add one in the phone's text-to-speech settings.")
            return
        }
        tts.setOnUtteranceProgressListener(
            object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) = progress(utteranceId, finished = false)

                override fun onDone(utteranceId: String?) = progress(utteranceId, finished = true)

                @Deprecated("Deprecated in the framework; the two-argument form below is used.")
                override fun onError(utteranceId: String?) = fail("Reading aloud stopped.")

                override fun onError(utteranceId: String?, errorCode: Int) = fail("Reading aloud stopped.")
            },
        )
        ready = true
        pending?.let { (parts, start) ->
            pending = null
            speak(parts, start)
        }
    }

    private fun speak(parts: List<String>, start: Int) {
        val tts = engine ?: return
        sentences = parts
        tts.stop()
        for (index in start until parts.size) {
            tts.speak(parts[index], TextToSpeech.QUEUE_ADD, null, utteranceId(index))
        }
        mutableState.value = ReadAloudState.Speaking(start, parts.size)
    }

    private fun progress(utteranceId: String?, finished: Boolean) {
        val index = utteranceId?.removePrefix(UTTERANCE_PREFIX)?.toIntOrNull() ?: return
        val total = sentences.size
        if (finished && index == total - 1) {
            mutableState.value = ReadAloudState.Idle
            onSentence(0)
        } else if (!finished) {
            mutableState.value = ReadAloudState.Speaking(index, total)
            onSentence(index)
        }
    }

    private fun fail(message: String) {
        Log.w(TAG, message)
        failed = message
        pending = null
        mutableState.value = ReadAloudState.Failed(message)
    }

    private fun utteranceId(index: Int) = "$UTTERANCE_PREFIX$index"

    companion object {
        private const val TAG = "YankReadAloud"
        private const val UTTERANCE_PREFIX = "yank-"
        private const val MAX_PART_CHARACTERS = 3500
        private val SENTENCE_END = Regex("(?<=[.!?…])\\s+|\\n+")

        /** The sentences of [text], long ones cut at a space so the voice can take each. The same text always splits the same way. */
        fun split(text: String): List<String> =
            text.split(SENTENCE_END).map { it.trim() }.filter { it.isNotEmpty() }.flatMap { sentence ->
                if (sentence.length <= MAX_PART_CHARACTERS) {
                    listOf(sentence)
                } else {
                    cut(sentence)
                }
            }

        private fun cut(sentence: String): List<String> {
            val parts = ArrayList<String>()
            var rest = sentence
            while (rest.length > MAX_PART_CHARACTERS) {
                val space = rest.lastIndexOf(' ', MAX_PART_CHARACTERS)
                val at = if (space > 0) space else MAX_PART_CHARACTERS
                parts += rest.substring(0, at).trim()
                rest = rest.substring(at).trim()
            }
            if (rest.isNotEmpty()) parts += rest
            return parts
        }
    }
}
