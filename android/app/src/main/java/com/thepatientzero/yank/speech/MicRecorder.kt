// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.util.Log
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlin.math.abs
import kotlin.math.sqrt

/** The sample rate the speech engine takes. */
const val SPEECH_SAMPLE_RATE = 16_000

/** Whether the person has let Yank use the microphone. */
fun hasMicrophonePermission(context: Context): Boolean =
    ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

/**
 * Records the microphone as 16 kHz mono float samples, the form the engine takes. [read] blocks, so call it from a
 * background thread in a loop until the recording should end, then call [stop].
 */
class MicRecorder {
    private var record: AudioRecord? = null
    private val chunk = FloatArray(CHUNK_SAMPLES)

    /** Starts recording. False when the microphone is not allowed or in use by something that will not share it. */
    @SuppressLint("MissingPermission")
    fun start(context: Context): Boolean {
        if (!hasMicrophonePermission(context)) return false
        val minimum = AudioRecord.getMinBufferSize(SPEECH_SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_FLOAT)
        if (minimum <= 0) return false
        val created = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                SPEECH_SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_FLOAT,
                maxOf(minimum, CHUNK_SAMPLES * Float.SIZE_BYTES * BUFFER_CHUNKS),
            )
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "Could not create the recorder: ${error.message}")
            return false
        }
        if (created.state != AudioRecord.STATE_INITIALIZED) {
            created.release()
            return false
        }
        return try {
            created.startRecording()
            record = created
            true
        } catch (error: IllegalStateException) {
            Log.w(TAG, "Could not start recording: ${error.message}")
            created.release()
            false
        }
    }

    /** Reads the next stretch of audio. Null when the recording has ended or failed. */
    suspend fun read(): FloatArray? = withContext(Dispatchers.IO) {
        val active = record ?: return@withContext null
        val count = active.read(chunk, 0, chunk.size, AudioRecord.READ_BLOCKING)
        if (count <= 0) null else chunk.copyOf(count)
    }

    fun stop() {
        record?.let {
            runCatching { it.stop() }
            it.release()
        }
        record = null
    }

    companion object {
        private const val TAG = "YankMic"
        private const val CHUNK_SAMPLES = SPEECH_SAMPLE_RATE / 10
        private const val BUFFER_CHUNKS = 8

        /** The loudness of [samples], from 0 (silence) to 1, for a level meter. */
        fun level(samples: FloatArray): Float {
            if (samples.isEmpty()) return 0f
            var sum = 0.0
            for (sample in samples) sum += (sample * sample).toDouble()
            return (sqrt(sum / samples.size).toFloat() * LEVEL_GAIN).coerceIn(0f, 1f)
        }

        /** The loudest sample in [samples], from 0 to 1. */
        fun peak(samples: FloatArray): Float = samples.maxOfOrNull { abs(it) } ?: 0f

        private const val LEVEL_GAIN = 6f
    }
}
