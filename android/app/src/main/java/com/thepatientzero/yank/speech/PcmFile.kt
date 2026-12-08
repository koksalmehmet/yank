// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import kotlin.math.abs

/**
 * A recording on disk: 16 kHz mono signed 16-bit little-endian samples, no header. A meeting is kept this way so an hour of
 * audio never has to fit in memory.
 */
class PcmFile(val file: File) {
    val sampleCount: Long get() = file.length() / BYTES_PER_SAMPLE
    val durationMs: Long get() = sampleCount * MS_PER_SECOND / SPEECH_SAMPLE_RATE

    /** Reads up to [count] samples from [start] as floats from -1 to 1. */
    fun read(start: Long, count: Int): FloatArray {
        val available = (sampleCount - start).coerceIn(0L, count.toLong()).toInt()
        val bytes = ByteArray(available * BYTES_PER_SAMPLE)
        RandomAccessFile(file, "r").use { input ->
            input.seek(start * BYTES_PER_SAMPLE)
            input.readFully(bytes)
        }
        return FloatArray(available) { index ->
            val low = bytes[index * 2].toInt() and BYTE_MASK
            val high = bytes[index * 2 + 1].toInt()
            ((high shl BITS_PER_BYTE) or low).toShort() / SHORT_SCALE
        }
    }

    /** Appends [samples] to the end of the file. */
    class Writer(file: File) : AutoCloseable {
        private val output = FileOutputStream(file, true)

        fun append(samples: FloatArray) {
            val bytes = ByteArray(samples.size * BYTES_PER_SAMPLE)
            for (index in samples.indices) {
                val value = (samples[index].coerceIn(-1f, 1f) * Short.MAX_VALUE).toInt()
                bytes[index * 2] = (value and BYTE_MASK).toByte()
                bytes[index * 2 + 1] = ((value shr BITS_PER_BYTE) and BYTE_MASK).toByte()
            }
            output.write(bytes)
        }

        override fun close() {
            output.fd.sync()
            output.close()
        }
    }

    companion object {
        private const val BYTES_PER_SAMPLE = 2
        private const val BYTE_MASK = 0xFF
        private const val BITS_PER_BYTE = 8
        private const val SHORT_SCALE = 32768f
        private const val MS_PER_SECOND = 1000L

        /** The quietest end for a piece cut from [chunk]: the end of the quietest 200 ms in its last five seconds. */
        fun quietCut(chunk: FloatArray): Int {
            val search = SEARCH_SECONDS * SPEECH_SAMPLE_RATE
            val window = WINDOW_MS * SPEECH_SAMPLE_RATE / MS_PER_SECOND.toInt()
            val from = (chunk.size - search).coerceAtLeast(0)
            var bestEnd = chunk.size
            var bestEnergy = Float.MAX_VALUE
            var position = from
            while (position + window <= chunk.size) {
                var energy = 0f
                for (index in position until position + window) energy += abs(chunk[index])
                if (energy < bestEnergy) {
                    bestEnergy = energy
                    bestEnd = position + window
                }
                position += window / 2
            }
            return bestEnd
        }

        const val PIECE_SECONDS = 30
        private const val SEARCH_SECONDS = 5
        private const val WINDOW_MS = 200
    }
}
