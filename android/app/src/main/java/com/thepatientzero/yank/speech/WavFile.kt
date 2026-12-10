// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import java.nio.ByteBuffer
import java.nio.ByteOrder

object WavFile {
    private const val HEADER_BYTES = 44
    private const val FORMAT_CHUNK_BYTES = 16
    private const val FORMAT_PCM: Short = 1
    private const val CHANNELS: Short = 1
    private const val BITS_PER_SAMPLE: Short = 16
    private const val BYTES_PER_SAMPLE = 2
    private const val PEAK = 32767f

    fun encode(samples: FloatArray, count: Int): ByteArray {
        val dataBytes = count * BYTES_PER_SAMPLE
        val buffer = ByteBuffer.allocate(HEADER_BYTES + dataBytes).order(ByteOrder.LITTLE_ENDIAN)
        buffer.put("RIFF".toByteArray(Charsets.US_ASCII))
        buffer.putInt(HEADER_BYTES - 8 + dataBytes)
        buffer.put("WAVE".toByteArray(Charsets.US_ASCII))
        buffer.put("fmt ".toByteArray(Charsets.US_ASCII))
        buffer.putInt(FORMAT_CHUNK_BYTES)
        buffer.putShort(FORMAT_PCM)
        buffer.putShort(CHANNELS)
        buffer.putInt(SPEECH_SAMPLE_RATE)
        buffer.putInt(SPEECH_SAMPLE_RATE * BYTES_PER_SAMPLE)
        buffer.putShort(BYTES_PER_SAMPLE.toShort())
        buffer.putShort(BITS_PER_SAMPLE)
        buffer.put("data".toByteArray(Charsets.US_ASCII))
        buffer.putInt(dataBytes)
        for (index in 0 until count) {
            buffer.putShort((samples[index].coerceIn(-1f, 1f) * PEAK).toInt().toShort())
        }
        return buffer.array()
    }
}
