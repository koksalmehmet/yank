// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** What the dictation key shows. */
sealed interface DictationState {
    data object Idle : DictationState
    data class Listening(val level: Float) : DictationState
    data object Working : DictationState
    data class Notice(val message: String, val needsSetup: Boolean) : DictationState
}

/**
 * One dictation at a time: record the microphone, turn the words into text on the phone and hand the text to [deliver]. The
 * keyboard taps the mic to start and again to finish ([toggle]); a screen can hold a key instead ([begin] and [end]).
 * [deliver] returns false when the text had nowhere to go. [editorGeneration] changes when the person moves to another field,
 * and then the text is dropped.
 */
class DictationSession(
    private val context: Context,
    private val speech: SpeechRuntime,
    private val scope: CoroutineScope,
    private val packageName: () -> String?,
    private val editorGeneration: () -> Long = { 0L },
    private val deliver: suspend (String) -> Boolean,
) {
    var state by mutableStateOf<DictationState>(DictationState.Idle)
        private set

    private var job: Job? = null
    private var recorder: MicRecorder? = null
    private var finishRequested = false
    private var speechJob = 0L

    /** The mic key: start, or finish and hand over what was said. */
    fun toggle() {
        when (state) {
            is DictationState.Listening -> end()
            DictationState.Working -> Unit
            else -> begin()
        }
    }

    /** Finishes the recording, as when a held key is let go. */
    fun end() {
        finishRequested = true
    }

    /** Throws away what was recorded, as when the person leaves the field. */
    fun cancel() {
        finishRequested = false
        if (speechJob != 0L) speech.abandon(speechJob)
        job?.cancel()
        job = null
        recorder?.stop()
        recorder = null
        state = DictationState.Idle
    }

    fun dismissNotice() {
        if (state is DictationState.Notice) state = DictationState.Idle
    }

    /** Starts listening, unless it already is or is writing down the last words. */
    fun begin() {
        if (state is DictationState.Listening || state == DictationState.Working) return
        if (!speech.isReady()) {
            state = DictationState.Notice(NOT_READY_MESSAGE, needsSetup = true)
            return
        }
        val mic = MicRecorder()
        if (!mic.start(context)) {
            state = DictationState.Notice("The microphone is in use by another app.", needsSetup = false)
            return
        }
        recorder = mic
        finishRequested = false
        val generation = editorGeneration()
        job = scope.launch {
            var samples = FloatArray(INITIAL_SAMPLES)
            var count = 0
            state = DictationState.Listening(0f)
            while (isActive && !finishRequested && count < MAX_SAMPLES) {
                val chunk = mic.read() ?: break
                if (count + chunk.size > samples.size) samples = samples.copyOf(minOf(samples.size * 2, MAX_SAMPLES + chunk.size))
                System.arraycopy(chunk, 0, samples, count, chunk.size)
                count += chunk.size
                state = DictationState.Listening(MicRecorder.level(chunk))
            }
            mic.stop()
            recorder = null
            if (!isActive) return@launch
            if (count < MIN_SAMPLES) {
                state = DictationState.Idle
                return@launch
            }
            state = DictationState.Working
            val number = speech.newJob()
            speechJob = number
            val result = speech.dictate(samples, count, number, packageName())
            speechJob = 0L
            if (!isActive) return@launch
            when (result) {
                is SpeechResult.Text -> {
                    if (editorGeneration() != generation) {
                        state = DictationState.Idle
                    } else if (deliver(result.text)) {
                        val fallback = if (result.fellBack) speech.fallbackNotice() else null
                        state = if (fallback != null) DictationState.Notice(fallback, needsSetup = false) else DictationState.Idle
                    } else {
                        state = DictationState.Notice("The words had nowhere to go.", needsSetup = false)
                    }
                }
                is SpeechResult.Failed -> state = noticeFor(result.reason)
            }
            if (state is DictationState.Notice) {
                delay(NOTICE_MS)
                dismissNotice()
            }
        }
    }

    private fun noticeFor(reason: SpeechFailure): DictationState = when (reason) {
        SpeechFailure.NothingHeard -> DictationState.Notice("Nothing was heard.", needsSetup = false)
        SpeechFailure.NoModel -> DictationState.Notice(NOT_READY_MESSAGE, needsSetup = true)
        SpeechFailure.NotOnThisDevice -> DictationState.Notice("Dictation does not run on this phone.", needsSetup = false)
        SpeechFailure.OutOfMemory -> DictationState.Notice("This phone ran out of memory. Try the English model.", needsSetup = true)
        SpeechFailure.Unusable -> DictationState.Notice("The speech model could not be used. Fetch it again in Yank, under Dictation.", needsSetup = true)
        is SpeechFailure.ProviderFailed -> DictationState.Notice(reason.message, needsSetup = false)
    }

    private companion object {
        const val NOT_READY_MESSAGE = "Allow the microphone and get a speech model in Yank, under Dictation, or use your provider for speech."
        const val MAX_SECONDS = 120
        const val MIN_TENTHS_OF_SECOND = 3
        const val INITIAL_SAMPLES = SPEECH_SAMPLE_RATE * 10
        const val MAX_SAMPLES = SPEECH_SAMPLE_RATE * MAX_SECONDS
        const val MIN_SAMPLES = SPEECH_SAMPLE_RATE * MIN_TENTHS_OF_SECOND / 10
        const val NOTICE_MS = 4_000L
    }
}
