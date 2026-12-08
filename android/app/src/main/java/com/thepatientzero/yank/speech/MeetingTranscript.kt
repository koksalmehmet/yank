// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import com.thepatientzero.yank.data.SavedSpeaker
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import java.util.Locale

/** One stretch of a meeting said by one speaker. [speaker] is an id like `S1`, or empty when speakers were not told apart. */
data class TranscriptSegment(val speaker: String, val startMs: Long, val endMs: Long, val text: String)

/** Builds a meeting's transcript from the words heard and the speaker turns, and reads it back for showing. */
object MeetingTranscript {
    private const val SEGMENT_GAP_MS = 2_000L
    private const val SEGMENT_MAX_MS = 60_000L
    private const val SECONDS_PER_MINUTE = 60L
    private const val MINUTES_PER_HOUR = 60L
    private const val MS_PER_SECOND = 1_000L

    /** Joins [words] into segments, cutting where the speaker changes, at a pause, or when a segment grows long. */
    fun segments(words: List<HeardWord>, turns: List<SpeakerTurn>?): List<TranscriptSegment> {
        val result = ArrayList<TranscriptSegment>()
        var speaker = ""
        var start = 0L
        var end = 0L
        val text = StringBuilder()
        fun flush() {
            if (text.isNotEmpty()) result += TranscriptSegment(speaker, start, end, text.toString())
            text.setLength(0)
        }
        for (word in words) {
            val trimmed = word.text.trim()
            if (trimmed.isEmpty()) continue
            val who = turns?.let { speakerAt(it, (word.startMs + word.endMs) / 2) }.orEmpty()
            val cut = text.isNotEmpty() &&
                (who != speaker || word.startMs - end > SEGMENT_GAP_MS || word.endMs - start > SEGMENT_MAX_MS)
            if (cut) flush()
            if (text.isEmpty()) {
                speaker = who
                start = word.startMs
            } else {
                text.append(' ')
            }
            text.append(trimmed)
            end = word.endMs
        }
        flush()
        return result
    }

    /** The id of the speaker talking at [timeMs], or the nearest turn when the engine found a gap. Empty with no turns. */
    private fun speakerAt(turns: List<SpeakerTurn>, timeMs: Long): String {
        val turn = turns.firstOrNull { timeMs in it.startMs..it.endMs }
            ?: turns.minByOrNull { minOf(kotlin.math.abs(it.startMs - timeMs), kotlin.math.abs(it.endMs - timeMs)) }
            ?: return ""
        return "S${turn.speaker}"
    }

    /** The speakers named in [segments], in the order they first speak. */
    fun speakers(segments: List<TranscriptSegment>): List<SavedSpeaker> =
        segments.map { it.speaker }.filter { it.isNotEmpty() }.distinct().map { SavedSpeaker(it, "Speaker ${it.removePrefix("S")}") }

    fun toJson(segments: List<TranscriptSegment>): ByteArray {
        val array = JsonArray(
            segments.map {
                JsonObject(
                    mapOf(
                        "speaker" to JsonPrimitive(it.speaker),
                        "start" to JsonPrimitive(it.startMs),
                        "end" to JsonPrimitive(it.endMs),
                        "text" to JsonPrimitive(it.text),
                    ),
                )
            },
        )
        return Json.encodeToString(JsonObject.serializer(), JsonObject(mapOf("segments" to array))).toByteArray(Charsets.UTF_8)
    }

    /** A transcript as lines to read: the time, the speaker's name when there is one, and what was said. */
    fun readable(json: String, speakers: List<SavedSpeaker>): String {
        val names = speakers.associate { it.id to it.name }
        val segments = runCatching { Json.parseToJsonElement(json).jsonObject["segments"]?.jsonArray }.getOrNull() ?: return json
        return segments.mapNotNull { element ->
            val segment = element as? JsonObject ?: return@mapNotNull null
            val text = (segment["text"] as? JsonPrimitive)?.contentOrNull ?: return@mapNotNull null
            val id = (segment["speaker"] as? JsonPrimitive)?.contentOrNull.orEmpty()
            val start = (segment["start"] as? JsonPrimitive)?.longOrNull ?: 0L
            val who = if (id.isEmpty()) "" else "${names[id] ?: id}: "
            "[${clock(start)}] $who$text"
        }.joinToString("\n\n")
    }

    private fun clock(ms: Long): String {
        val totalSeconds = ms / MS_PER_SECOND
        val hours = totalSeconds / (SECONDS_PER_MINUTE * MINUTES_PER_HOUR)
        val minutes = totalSeconds / SECONDS_PER_MINUTE % MINUTES_PER_HOUR
        val seconds = totalSeconds % SECONDS_PER_MINUTE
        return if (hours > 0) {
            String.format(Locale.ROOT, "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            String.format(Locale.ROOT, "%d:%02d", minutes, seconds)
        }
    }
}
