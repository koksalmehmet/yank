// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.util.Log
import java.io.File

/** One word the engine heard, with where it starts and ends in the audio. */
data class HeardWord(val startMs: Long, val endMs: Long, val text: String)

/** What the engine heard: the text and its words. */
data class Heard(val text: String, val words: List<HeardWord>)

/** One stretch of one speaker, as the speaker-labelling model found it. Speakers count from 1. */
data class SpeakerTurn(val startMs: Long, val endMs: Long, val speaker: Int)

/** A vocabulary term and the spellings the engine may write instead of it (Settings, "vocabulary"). */
data class EngineTerm(val term: String, val soundsLike: List<String>)

/**
 * The JNI side of the speech engine: transcribe.cpp (MIT) built into libyankspeech.so for arm64-v8a. Every call takes 16 kHz
 * mono float audio. The library is absent on other kinds of phone, and [isAvailable] says so.
 */
object SpeechEngine {
    private const val TAG = "YankSpeech"
    private const val LIBRARY = "yankspeech"
    private const val MAX_THREADS = 4

    val isAvailable: Boolean by lazy {
        try {
            System.loadLibrary(LIBRARY)
            true
        } catch (error: UnsatisfiedLinkError) {
            Log.w(TAG, "The speech engine is not on this device: ${error.message}")
            false
        }
    }

    private external fun load(file: String, threads: Int): Long
    private external fun outOfMemory(): Boolean
    private external fun free(handle: Long)
    private external fun abort(job: Long)
    private external fun decode(
        handle: Long,
        samples: FloatArray,
        count: Int,
        language: String?,
        vocabulary: Array<String>,
        soundsLike: Array<String>,
        soundsLikeTerm: IntArray,
        job: Long,
    ): ByteArray?
    private external fun loadDiarizer(file: String, threads: Int): Long
    private external fun freeDiarizer(handle: Long)
    private external fun diarizeFile(handle: Long, file: String, job: Long): LongArray?

    /** Why a model could not be opened. */
    sealed interface OpenFailure {
        data object NotOnThisDevice : OpenFailure
        data object OutOfMemory : OpenFailure
        data object UnusableFile : OpenFailure
    }

    /** A speech model held in memory. Close it when it is not needed; opening costs a second or two. */
    class Transcriber internal constructor(private var handle: Long) : AutoCloseable {
        /** Decodes [count] samples. Null when the run failed or [abandon] was called for [job]. */
        @Synchronized
        fun transcribe(samples: FloatArray, count: Int, language: String?, terms: List<EngineTerm>, job: Long): Heard? {
            check(handle != 0L) { "The speech model is closed" }
            val spellings = terms.flatMapIndexed { index, term -> term.soundsLike.map { index to it } }
            val bytes = decode(
                handle,
                samples,
                count,
                language?.takeIf { it.isNotBlank() },
                terms.map { it.term }.toTypedArray(),
                spellings.map { it.second }.toTypedArray(),
                spellings.map { it.first }.toIntArray(),
                job,
            ) ?: return null
            return parse(String(bytes, Charsets.UTF_8))
        }

        @Synchronized
        override fun close() {
            if (handle != 0L) free(handle)
            handle = 0L
        }
    }

    /** The speaker-labelling model, held in memory. */
    class Diarizer internal constructor(private var handle: Long) : AutoCloseable {
        /** Who spoke when in a recording file of 16 kHz mono 16-bit samples. Null when the run failed or was abandoned. */
        @Synchronized
        fun turns(recording: File, job: Long): List<SpeakerTurn>? {
            check(handle != 0L) { "The speaker model is closed" }
            val flat = diarizeFile(handle, recording.path, job) ?: return null
            return (0 until flat.size / 3).map { SpeakerTurn(flat[it * 3], flat[it * 3 + 1], flat[it * 3 + 2].toInt()) }
        }

        @Synchronized
        override fun close() {
            if (handle != 0L) freeDiarizer(handle)
            handle = 0L
        }
    }

    /** Opens the verified model file, or says why not. */
    fun open(file: File, threads: Int = defaultThreads()): Result<Transcriber> {
        if (!isAvailable) return Result.failure(OpenException(OpenFailure.NotOnThisDevice))
        val handle = load(file.path, threads)
        return if (handle != 0L) Result.success(Transcriber(handle)) else Result.failure(OpenException(failureNow()))
    }

    fun openDiarizer(file: File, threads: Int = defaultThreads()): Result<Diarizer> {
        if (!isAvailable) return Result.failure(OpenException(OpenFailure.NotOnThisDevice))
        val handle = loadDiarizer(file.path, threads)
        return if (handle != 0L) Result.success(Diarizer(handle)) else Result.failure(OpenException(failureNow()))
    }

    /** Stops the run of [job] at the next stretch of speech it would decode. */
    fun abandon(job: Long) = abort(job)

    class OpenException(val failure: OpenFailure) : Exception(failure.toString())

    private fun failureNow(): OpenFailure = if (outOfMemory()) OpenFailure.OutOfMemory else OpenFailure.UnusableFile

    private fun defaultThreads(): Int = Runtime.getRuntime().availableProcessors().coerceIn(1, MAX_THREADS)

    /** The first line is the text; each later line is "start", "end" and a word, separated by tabs. */
    private fun parse(raw: String): Heard {
        val lines = raw.split('\n')
        val words = lines.drop(1).mapNotNull { line ->
            val parts = line.split('\t', limit = 3)
            val start = parts.getOrNull(0)?.toLongOrNull()
            val end = parts.getOrNull(1)?.toLongOrNull()
            val text = parts.getOrNull(2)
            if (start == null || end == null || text == null) null else HeardWord(start, end, text)
        }
        return Heard(lines.first().trim(), words)
    }
}
