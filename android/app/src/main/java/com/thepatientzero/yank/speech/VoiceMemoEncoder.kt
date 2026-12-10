// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream

object VoiceMemoEncoder {
    const val MIME_TYPE = "audio/mp4"
    const val EXTENSION = "m4a"

    private const val BIT_RATE = 48_000
    private const val CHANNELS = 1
    private const val INPUT_BYTES = 16 * 1024
    private const val TIMEOUT_US = 10_000L
    private const val BYTES_PER_SAMPLE = 2
    private const val US_PER_SECOND = 1_000_000L

    fun encode(source: PcmFile, target: File) {
        try {
            run(source.file, target)
        } catch (error: IOException) {
            target.delete()
            throw error
        } catch (error: IllegalStateException) {
            target.delete()
            throw IOException("Could not encode the recording.", error)
        } catch (error: IllegalArgumentException) {
            target.delete()
            throw IOException("Could not encode the recording.", error)
        }
    }

    private fun run(source: File, target: File) {
        val format = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SPEECH_SAMPLE_RATE, CHANNELS).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, INPUT_BYTES)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        val muxer = MediaMuxer(target.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var muxerStarted = false
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            val info = MediaCodec.BufferInfo()
            val chunk = ByteArray(INPUT_BYTES)
            var track = -1
            var inputDone = false
            var outputDone = false
            var presentationUs = 0L
            FileInputStream(source).use { input ->
                while (!outputDone) {
                    if (!inputDone) {
                        val index = codec.dequeueInputBuffer(TIMEOUT_US)
                        if (index >= 0) {
                            val buffer = checkNotNull(codec.getInputBuffer(index)) { "The encoder gave no input buffer." }
                            buffer.clear()
                            val read = readWhole(input, chunk, minOf(chunk.size, buffer.remaining()))
                            if (read == 0) {
                                codec.queueInputBuffer(index, 0, 0, presentationUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                inputDone = true
                            } else {
                                buffer.put(chunk, 0, read)
                                codec.queueInputBuffer(index, 0, read, presentationUs, 0)
                                presentationUs += (read / BYTES_PER_SAMPLE) * US_PER_SECOND / SPEECH_SAMPLE_RATE
                            }
                        }
                    }
                    val output = codec.dequeueOutputBuffer(info, TIMEOUT_US)
                    when {
                        output == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            track = muxer.addTrack(codec.outputFormat)
                            muxer.start()
                            muxerStarted = true
                        }
                        output >= 0 -> {
                            val data = checkNotNull(codec.getOutputBuffer(output)) { "The encoder gave no output buffer." }
                            if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                            if (info.size > 0 && muxerStarted) {
                                data.position(info.offset)
                                data.limit(info.offset + info.size)
                                muxer.writeSampleData(track, data, info)
                            }
                            codec.releaseOutputBuffer(output, false)
                            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                        }
                    }
                }
            }
        } finally {
            runCatching { codec.stop() }
            codec.release()
            if (muxerStarted) runCatching { muxer.stop() }
            muxer.release()
        }
    }

    private fun readWhole(input: InputStream, into: ByteArray, count: Int): Int {
        val wanted = count - count % BYTES_PER_SAMPLE
        var filled = 0
        while (filled < wanted) {
            val read = input.read(into, filled, wanted - filled)
            if (read < 0) break
            filled += read
        }
        return filled - filled % BYTES_PER_SAMPLE
    }
}
