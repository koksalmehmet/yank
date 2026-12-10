// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Context
import android.text.format.DateFormat
import android.util.Log
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.Date

class VoiceMemo(
    private val context: Context,
    private val speech: SpeechRuntime,
    private val saved: SavedRepository,
    private val scope: CoroutineScope,
) {
    private val directory: File get() = context.noBackupFilesDir

    suspend fun record(stopRequested: () -> Boolean, onProgress: (elapsedMs: Long, level: Float) -> Unit): PcmFile? {
        withContext(Dispatchers.IO) { removeLeftovers() }
        val mic = MicRecorder()
        if (!mic.start(context)) return null
        val file = File(directory, "$RECORDING_PREFIX${System.nanoTime()}$RECORDING_SUFFIX")
        try {
            withContext(Dispatchers.IO) {
                PcmFile.Writer(file).use { writer ->
                    var samples = 0L
                    while (!stopRequested() && samples < MAX_SAMPLES) {
                        val chunk = mic.read() ?: break
                        writer.append(chunk)
                        samples += chunk.size
                        onProgress(samples * MS_PER_SECOND / SPEECH_SAMPLE_RATE, MicRecorder.level(chunk))
                    }
                }
            }
        } finally {
            mic.stop()
        }
        return PcmFile(file)
    }

    fun isWorthKeeping(recording: PcmFile): Boolean = recording.durationMs >= MIN_MS

    fun discard(recording: PcmFile) {
        recording.file.delete()
    }

    suspend fun save(recording: PcmFile): SavedItemEntity {
        val audio = File(directory, "$RECORDING_PREFIX${System.nanoTime()}.${VoiceMemoEncoder.EXTENSION}")
        var stored = false
        try {
            withContext(Dispatchers.IO) { VoiceMemoEncoder.encode(recording, audio) }
            val item = saved.createVoice(audio, recording.durationMs, VoiceMemoEncoder.MIME_TYPE, nameNow(), transcript = null)
            stored = true
            scope.launch { transcribe(item.id, recording) }
            return item
        } finally {
            if (!stored) {
                audio.delete()
                recording.file.delete()
            }
        }
    }

    private suspend fun transcribe(id: String, recording: PcmFile) {
        try {
            if (!SpeechEngine.isAvailable || speech.chosenModel() == null) return
            val job = speech.newJob()
            when (val result = speech.transcribeRecording(recording, job) {}) {
                is SpeechRuntime.LongResult.Done -> {
                    val text = MeetingTranscript.segments(result.words, null).joinToString("\n") { it.text }
                    if (text.isNotBlank()) saved.setTranscript(id, text)
                }
                is SpeechRuntime.LongResult.Failed -> Log.w(TAG, "Could not write down the voice memo: ${result.reason}")
            }
        } finally {
            recording.file.delete()
        }
    }

    private fun nameNow(): String {
        val now = Date()
        return "$NAME_PREFIX ${DateFormat.getMediumDateFormat(context).format(now)} ${DateFormat.getTimeFormat(context).format(now)}"
    }

    private fun removeLeftovers() {
        val cutoff = System.currentTimeMillis() - LEFTOVER_AGE_MS
        directory.listFiles { file -> file.name.startsWith(RECORDING_PREFIX) && file.lastModified() < cutoff }?.forEach { it.delete() }
    }

    private companion object {
        const val TAG = "YankVoiceMemo"
        const val NAME_PREFIX = "Voice memo"
        const val RECORDING_PREFIX = "voice_memo_"
        const val RECORDING_SUFFIX = ".pcm"
        const val MS_PER_SECOND = 1_000L
        const val MIN_MS = 500L
        const val MAX_SAMPLES = 60L * 60L * SPEECH_SAMPLE_RATE
        const val LEFTOVER_AGE_MS = 24L * 60L * 60L * 1000L
    }
}
