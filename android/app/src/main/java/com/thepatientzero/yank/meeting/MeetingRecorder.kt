// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.meeting

import android.content.Context
import android.content.Intent
import android.text.format.DateFormat
import android.util.Log
import androidx.core.content.ContextCompat
import com.thepatientzero.yank.data.LibraryAi
import com.thepatientzero.yank.data.MeetingNotes
import com.thepatientzero.yank.data.SavedRepository
import com.thepatientzero.yank.data.SavedSpeaker
import com.thepatientzero.yank.speech.HeardWord
import com.thepatientzero.yank.speech.MeetingTranscript
import com.thepatientzero.yank.speech.MicRecorder
import com.thepatientzero.yank.speech.PcmFile
import com.thepatientzero.yank.speech.SPEECH_SAMPLE_RATE
import com.thepatientzero.yank.speech.SpeechFailure
import com.thepatientzero.yank.speech.SpeechRuntime
import com.thepatientzero.yank.speech.TranscriptSegment
import com.thepatientzero.yank.speech.VoiceMemoEncoder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.util.Date

/** What the meeting recorder is doing. */
sealed interface MeetingState {
    data object Idle : MeetingState
    /** [lines] are the stretches already written down, with no speaker: speakers are told apart once the recording ends. */
    data class Recording(
        val name: String,
        val startedAtMs: Long,
        val level: Float,
        val lines: List<TranscriptSegment> = emptyList(),
    ) : MeetingState
    data class Processing(val name: String, val progress: Float) : MeetingState
    data class Saved(val itemId: String, val note: String? = null) : MeetingState
    data class Failed(val message: String) : MeetingState
}

/** A recording that was cut short, for instance when the phone shut the app down, and is still on this phone. */
data class UnfinishedRecording(val file: File, val startedAtMs: Long, val durationMs: Long)

/**
 * Records a meeting with the microphone, writes it to a file on this phone, then turns it into a Saved meeting: transcript,
 * speakers when the speaker model is installed, and a name from the calendar. The audio stays on this phone until the person
 * deletes it; only the transcript syncs. A foreground service keeps the phone from stopping the app while it listens.
 */
class MeetingRecorder(
    private val context: Context,
    private val speech: SpeechRuntime,
    private val saved: SavedRepository,
    private val notes: LibraryAi,
    private val scope: CoroutineScope,
) {
    private val mutableState = MutableStateFlow<MeetingState>(MeetingState.Idle)
    val state: StateFlow<MeetingState> = mutableState.asStateFlow()

    private var job: Job? = null

    @Volatile
    private var activeFile: File? = null
    @Volatile
    private var stopRequested = false
    @Volatile
    private var discardRequested = false
    @Volatile
    private var recordingEnded = false

    private val directory: File get() = File(context.filesDir, DIRECTORY).also { it.mkdirs() }

    /** Recordings that never became meetings. */
    fun unfinished(): List<UnfinishedRecording> =
        directory.listFiles { file -> file.name.startsWith(PREFIX) && file.name.endsWith(".$EXTENSION") }.orEmpty()
            .filter { it != activeFile }
            .mapNotNull { file ->
                val started = file.name.removePrefix(PREFIX).removeSuffix(".$EXTENSION").toLongOrNull() ?: return@mapNotNull null
                UnfinishedRecording(file, started, PcmFile(file).durationMs)
            }
            .sortedByDescending { it.startedAtMs }

    private fun removeItemAudioLeftovers() {
        directory.listFiles { file -> file.name.endsWith(".$EXTENSION") && !file.name.startsWith(PREFIX) }
            ?.forEach { it.delete() }
    }

    fun discard(recording: UnfinishedRecording) {
        recording.file.delete()
    }

    /** Starts recording. [name] is what the person typed, or blank to take the calendar's or the time's. */
    fun start(name: String) {
        if (job?.isActive == true) return
        if (!speech.isReady()) {
            mutableState.value = MeetingState.Failed(NOT_READY_MESSAGE)
            return
        }
        removeItemAudioLeftovers()
        val startedAt = System.currentTimeMillis()
        val file = File(directory, "$PREFIX$startedAt.$EXTENSION")
        val mic = MicRecorder()
        if (!mic.start(context)) {
            mutableState.value = MeetingState.Failed("The microphone is in use by another app.")
            return
        }
        stopRequested = false
        discardRequested = false
        recordingEnded = false
        activeFile = file
        job = scope.launch {
            val title = name.trim().ifEmpty { CalendarNames.eventTitleAt(context, startedAt) ?: defaultName(startedAt) }
            mutableState.value = MeetingState.Recording(title, startedAt, 0f)
            ContextCompat.startForegroundService(context, Intent(context, MeetingService::class.java))
            val live = LiveTranscript()
            val liveJob = speech.newJob()
            val liveWork = launch { transcribeWhileRecording(file, live, liveJob) }
            try {
                PcmFile.Writer(file).use { writer ->
                    var samples = 0L
                    while (!stopRequested && samples < MAX_SAMPLES) {
                        val chunk = mic.read() ?: break
                        writer.append(chunk)
                        samples += chunk.size
                        val level = MicRecorder.level(chunk)
                        mutableState.update { current -> (current as? MeetingState.Recording)?.copy(level = level) ?: current }
                    }
                }
            } catch (error: java.io.IOException) {
                Log.w(TAG, "Writing the recording failed: ${error.message}")
                mutableState.value = MeetingState.Failed("The recording could not be written. Is the phone full?")
                speech.abandon(liveJob)
                return@launch
            } finally {
                mic.stop()
                recordingEnded = true
            }
            if (discardRequested) {
                speech.abandon(liveJob)
                liveWork.cancelAndJoin()
                file.delete()
                activeFile = null
                mutableState.value = MeetingState.Idle
                return@launch
            }
            liveWork.join()
            process(file, startedAt, title, live)
        }
    }

    /** What has been written down while the recording runs: the words, and how far into the audio they reach. */
    private class LiveTranscript {
        val words = mutableListOf<HeardWord>()
        var coveredSamples = 0L

        @Volatile
        var fellBack = false
    }

    /**
     * Writes down each full piece of the recording as it is made, so the screen can show it. It stops when the microphone
     * does; the rest, and the speakers, are done by [process].
     */
    private suspend fun transcribeWhileRecording(file: File, live: LiveTranscript, job: Long) {
        val recording = PcmFile(file)
        while (!recordingEnded) {
            if (recording.sampleCount - live.coveredSamples < LIVE_PIECE_SAMPLES) {
                delay(LIVE_POLL_MS)
                continue
            }
            when (val piece = speech.transcribePiece(recording, live.coveredSamples, ended = false, job = job, pieceSeconds = LIVE_PIECE_SECONDS)) {
                is SpeechRuntime.PieceResult.Failed -> {
                    Log.w(TAG, "Writing down while recording stopped: ${piece.reason}")
                    return
                }
                is SpeechRuntime.PieceResult.Done -> {
                    live.words += piece.words
                    if (piece.fellBack) live.fellBack = true
                    live.coveredSamples += piece.samples
                    val lines = MeetingTranscript.segments(live.words, null)
                    mutableState.update { current -> (current as? MeetingState.Recording)?.copy(lines = lines) ?: current }
                }
            }
        }
    }

    /** Ends the recording and starts turning it into a meeting. */
    fun stop() {
        stopRequested = true
    }

    /** Throws away the recording in progress: the audio is deleted and nothing is written down. */
    fun discardRecording() {
        if (mutableState.value !is MeetingState.Recording) return
        discardRequested = true
        stopRequested = true
    }

    /** Turns a recording that was cut short into a meeting. */
    fun finish(recording: UnfinishedRecording) {
        if (job?.isActive == true) return
        activeFile = recording.file
        job = scope.launch {
            ContextCompat.startForegroundService(context, Intent(context, MeetingService::class.java))
            process(recording.file, recording.startedAtMs, defaultName(recording.startedAtMs))
        }
    }

    /** Clears a result or failure the screen has shown. */
    fun acknowledge() {
        if (mutableState.value is MeetingState.Saved || mutableState.value is MeetingState.Failed) {
            mutableState.value = MeetingState.Idle
        }
    }

    private suspend fun process(file: File, startedAtMs: Long, title: String, live: LiveTranscript? = null) {
        val recording = PcmFile(file)
        if (recording.durationMs < MIN_MEETING_MS) {
            file.delete()
            activeFile = null
            mutableState.value = MeetingState.Failed("That was too short to keep.")
            return
        }
        mutableState.value = MeetingState.Processing(title, 0f)
        val jobNumber = speech.newJob()
        val audio = File(directory, "${file.nameWithoutExtension}.${VoiceMemoEncoder.EXTENSION}")
        try {
            var fellBack = live?.fellBack == true
            val words = live?.words.orEmpty() + when (
                val result = speech.transcribeRecording(recording, jobNumber, from = live?.coveredSamples ?: 0L) { done ->
                    mutableState.value = MeetingState.Processing(title, done * TRANSCRIBE_SHARE)
                }
            ) {
                is SpeechRuntime.LongResult.Done -> {
                    if (result.fellBack) fellBack = true
                    result.words
                }
                is SpeechRuntime.LongResult.Failed -> {
                    mutableState.value = MeetingState.Failed(messageFor(result.reason))
                    return
                }
            }
            if (words.isEmpty()) {
                mutableState.value = MeetingState.Failed("Nothing was heard in that recording. It is still on this phone.")
                return
            }
            mutableState.value = MeetingState.Processing(title, TRANSCRIBE_SHARE)
            val turns = speech.speakerTurns(recording, jobNumber)
            val segments = MeetingTranscript.segments(words, turns)
            val speakers = MeetingTranscript.speakers(segments)
            val written = writeNotes(segments, speakers, startedAtMs)
            try {
                withContext(Dispatchers.IO) { VoiceMemoEncoder.encode(recording, audio) }
            } catch (error: IOException) {
                Log.w(TAG, "Could not keep the recording as audio: ${error.message}")
                mutableState.value = MeetingState.Failed("The recording could not be stored. It is still on this phone.")
                return
            }
            val entity = saved.createMeeting(
                name = title,
                startedAtMs = startedAtMs,
                endedAtMs = startedAtMs + recording.durationMs,
                speakers = speakers,
                transcript = MeetingTranscript.toJson(segments),
                summary = written?.summary.orEmpty(),
                decisions = written?.decisions.orEmpty(),
                todos = written?.todos.orEmpty(),
                audio = audio,
            )
            if (entity == null) {
                mutableState.value = MeetingState.Failed("The transcript is too long to save. The recording is still on this phone.")
                return
            }
            file.delete()
            mutableState.value = MeetingState.Saved(entity.id, if (fellBack) speech.fallbackNotice() else null)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "Turning the recording into a meeting failed: ${error.message}", error)
            mutableState.value = MeetingState.Failed("The meeting could not be written down. The recording is still on this phone.")
        } finally {
            audio.delete()
            activeFile = null
        }
    }

    /**
     * The summary, decisions and to-dos of the meeting from the person's own provider, or null when none is set up or it could
     * not write them: the meeting is saved with its transcript either way.
     */
    private suspend fun writeNotes(segments: List<TranscriptSegment>, speakers: List<SavedSpeaker>, startedAtMs: Long): MeetingNotes? {
        if (!notes.isReady) return null
        val names = speakers.associate { it.id to it.name }
        val transcript = segments.joinToString("\n") { segment -> names[segment.speaker]?.let { "$it: " }.orEmpty() + segment.text }
        return try {
            notes.meetingNotes(transcript, startedAtMs)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(TAG, "The provider could not write the meeting notes: ${error.message}")
            null
        }
    }

    private fun messageFor(reason: SpeechFailure): String = when (reason) {
        SpeechFailure.NoModel -> NOT_READY_MESSAGE
        SpeechFailure.NotOnThisDevice -> "Dictation does not run on this phone."
        SpeechFailure.OutOfMemory -> "This phone ran out of memory. Try the English model. The recording is still on this phone."
        SpeechFailure.Unusable -> "The speech model could not be used. Fetch it again under Dictation. The recording is still on this phone."
        SpeechFailure.NothingHeard -> "Nothing was heard in that recording. It is still on this phone."
        is SpeechFailure.ProviderFailed -> "${reason.message} The recording is still on this phone."
    }

    private fun defaultName(startedAtMs: Long): String {
        val date = Date(startedAtMs)
        return "Meeting " + DateFormat.getMediumDateFormat(context).format(date) + " " + DateFormat.getTimeFormat(context).format(date)
    }

    companion object {
        private const val TAG = "YankMeeting"
        private const val DIRECTORY = "meetings"
        private const val PREFIX = "recording-"
        private const val EXTENSION = "pcm"
        private const val NOT_READY_MESSAGE = "Allow the microphone and get a speech model first, under Dictation, or use your provider for speech."
        private const val MAX_HOURS = 3L
        private const val MAX_SAMPLES = MAX_HOURS * 60L * 60L * SPEECH_SAMPLE_RATE
        private const val MIN_MEETING_MS = 5_000L
        private const val TRANSCRIBE_SHARE = 0.85f
        private const val LIVE_PIECE_SECONDS = 10
        private const val LIVE_PIECE_SAMPLES = LIVE_PIECE_SECONDS * SPEECH_SAMPLE_RATE
        private const val LIVE_POLL_MS = 2_000L
    }
}
