// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.meetings

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.text.format.DateFormat
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.thepatientzero.yank.meeting.CalendarNames
import com.thepatientzero.yank.meeting.MeetingRecorder
import com.thepatientzero.yank.meeting.MeetingState
import com.thepatientzero.yank.meeting.UnfinishedRecording
import com.thepatientzero.yank.speech.SpeechRuntime
import com.thepatientzero.yank.speech.TranscriptSegment
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.speech.SpeechModelSetup
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import java.util.Date
import java.util.Locale

private val TOP_BAR_HEIGHT = 56.dp
private val TOP_BAR_SIDE = 48.dp
private val RECORDING_DOT = 8.dp
private val STOP_ICON = 18.dp
private const val SECONDS_PER_MINUTE = 60L
private const val MINUTES_PER_HOUR = 60L
private const val MS_PER_SECOND = 1_000L

/** Meetings: record one, see it being written down, and handle recordings that were cut short. */
@Composable
fun MeetingsScreen(
    recorder: MeetingRecorder,
    speech: SpeechRuntime,
    onOpenSaved: (String) -> Unit,
    onOpenDictation: () -> Unit,
    onAskMeetings: (() -> Unit)?,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val colors = LocalYankColors.current
    val state by recorder.state.collectAsState()
    var name by remember { mutableStateOf("") }
    var ready by remember { mutableStateOf(speech.isReady()) }
    var calendarAllowed by remember { mutableStateOf(CalendarNames.hasPermission(context)) }
    var unfinished by remember { mutableStateOf(recorder.unfinished()) }
    var confirmDiscard by remember { mutableStateOf(false) }
    val modelStates = speech.models.catalog.speechModels.map { speech.models.state(it).collectAsState().value }
    LaunchedEffect(modelStates) { ready = speech.isReady() }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        ready = speech.isReady()
        calendarAllowed = CalendarNames.hasPermission(context)
        unfinished = recorder.unfinished()
    }
    LaunchedEffect(state::class) { unfinished = recorder.unfinished() }
    val calendarLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { calendarAllowed = it }
    val notificationLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        recorder.start(name)
    }

    fun startRecording() {
        val needsNotificationPermission = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        if (needsNotificationPermission) notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS) else recorder.start(name)
    }

    val recording = state as? MeetingState.Recording
    Column(modifier = Modifier.fillMaxSize().background(colors.canvas).statusBarsPadding()) {
        Row(
            modifier = Modifier.fillMaxWidth().height(TOP_BAR_HEIGHT).padding(horizontal = YankSpace.s2),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back") }
            }
            Text(
                text = recording?.name ?: "Meetings",
                style = MaterialTheme.typography.titleMedium,
                textAlign = if (recording == null) TextAlign.Center else TextAlign.Start,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (recording == null) Spacer(modifier = Modifier.width(TOP_BAR_SIDE)) else RecordingTag()
        }
        if (recording != null) {
            RecordingBody(recording, onStop = recorder::stop, onDiscard = { confirmDiscard = true })
        } else Column(modifier = Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
            when (val current = state) {
                is MeetingState.Recording -> Unit
                MeetingState.Idle -> {
                    if (!ready) {
                        SpeechModelSetup(speech.models)
                        Hint("To record, allow the microphone and get a speech model under Dictation.")
                        YankSecondaryButton(
                            onClick = onOpenDictation,
                            modifier = Modifier.padding(horizontal = YankSpace.s3),
                        ) { Text("Open Dictation", color = colors.text) }
                    }
                    Column(modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s2)) {
                        YankField(
                            label = "Name",
                            value = name,
                            onValueChange = { name = it },
                            placeholder = if (calendarAllowed) "From your calendar, or the time" else "The time",
                        )
                    }
                    if (!calendarAllowed) {
                        GroupCard {
                            GroupRow(
                                title = "Name meetings from your calendar",
                                subtitle = "Yank only reads which event is on now.",
                                showChevron = true,
                                divider = false,
                                onClick = { calendarLauncher.launch(Manifest.permission.READ_CALENDAR) },
                            )
                        }
                    }
                    Row(modifier = Modifier.fillMaxWidth().padding(YankSpace.s4)) {
                        YankButton(onClick = ::startRecording, enabled = ready, modifier = Modifier.fillMaxWidth()) { Text("Record a meeting") }
                    }
                    if (onAskMeetings != null) {
                        GroupCard {
                            GroupRow(title = "Ask your meetings", showChevron = true, divider = false, onClick = onAskMeetings)
                        }
                    }
                    Hint(
                        "The recording is saved with the meeting and syncs with it until you delete it. " +
                            "Install the speaker model under Dictation to tell speakers apart.",
                    )
                }
                is MeetingState.Processing -> {
                    Text(
                        text = "Writing down ${current.name}",
                        fontSize = YankType.body,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s3),
                    )
                    LinearProgressIndicator(
                        progress = { current.progress },
                        trackColor = colors.fill,
                        modifier = Modifier.fillMaxWidth().padding(horizontal = YankSpace.s4),
                    )
                    Hint(
                        if (speech.usesProvider()) {
                            "Your provider is writing this down, so the audio goes to it. This can take a while for a long meeting. You can leave this screen."
                        } else {
                            "This runs on your phone and can take a while for a long meeting. You can leave this screen."
                        },
                    )
                }
                is MeetingState.Saved -> {
                    Hint("Saved. You find it under Saved, with its transcript.")
                    current.note?.let { Hint(it) }
                    Row(modifier = Modifier.fillMaxWidth().padding(horizontal = YankSpace.s4)) {
                        YankButton(onClick = { recorder.acknowledge(); onOpenSaved(current.itemId) }) { Text("Open it") }
                        Spacer(modifier = Modifier.width(YankSpace.s2))
                        YankSecondaryButton(onClick = recorder::acknowledge) { Text("Done") }
                    }
                }
                is MeetingState.Failed -> {
                    Text(
                        text = current.message,
                        fontSize = YankType.body,
                        color = colors.bad,
                        modifier = Modifier.padding(YankSpace.s4),
                    )
                    YankSecondaryButton(onClick = recorder::acknowledge, modifier = Modifier.padding(horizontal = YankSpace.s3)) { Text("OK") }
                }
            }
            if (unfinished.isNotEmpty() && state !is MeetingState.Processing) {
                GroupTitle("Recordings that were cut short")
                GroupCard {
                    unfinished.forEachIndexed { index, recording ->
                        UnfinishedRow(
                            recording = recording,
                            divider = index < unfinished.lastIndex,
                            onFinish = { recorder.finish(recording) },
                            onDiscard = {
                                recorder.discard(recording)
                                unfinished = recorder.unfinished()
                            },
                            ready = ready,
                        )
                    }
                }
            }
            Spacer(modifier = Modifier.height(YankSpace.s6))
        }
    }
    if (confirmDiscard) {
        AlertDialog(
            onDismissRequest = { confirmDiscard = false },
            title = { Text("Throw this recording away?") },
            text = { Text("The audio is deleted and nothing is written down.") },
            confirmButton = {
                YankSecondaryButton(onClick = {
                    confirmDiscard = false
                    recorder.discardRecording()
                }) { Text("Discard recording", color = colors.bad) }
            },
            dismissButton = { YankSecondaryButton(onClick = { confirmDiscard = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun RecordingTag() {
    val colors = LocalYankColors.current
    Row(
        modifier = Modifier.padding(horizontal = YankSpace.s3),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
    ) {
        Box(modifier = Modifier.size(RECORDING_DOT).background(colors.bad, CircleShape))
        Text("Recording", fontSize = YankType.meta, color = colors.text2)
    }
}

/** The lines written down so far, scrolling, with Stop and Discard fixed below them. */
@Composable
private fun ColumnScope.RecordingBody(recording: MeetingState.Recording, onStop: () -> Unit, onDiscard: () -> Unit) {
    val colors = LocalYankColors.current
    val listState = rememberLazyListState()
    LaunchedEffect(recording.lines.size) {
        if (recording.lines.isNotEmpty()) listState.animateScrollToItem(recording.lines.lastIndex)
    }
    if (recording.lines.isEmpty()) {
        Hint("What is said shows up here a few seconds after.")
    }
    LazyColumn(state = listState, modifier = Modifier.weight(1f).fillMaxWidth()) {
        items(recording.lines) { line -> TranscriptLine(line) }
    }
    Column(
        modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(YankSpace.s4),
        verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
    ) {
        YankButton(onClick = onStop, modifier = Modifier.fillMaxWidth()) {
            Icon(Icons.Outlined.Stop, contentDescription = null, modifier = Modifier.size(STOP_ICON))
            Spacer(modifier = Modifier.width(YankSpace.s2))
            Text("Stop and write notes")
        }
        YankSecondaryButton(onClick = onDiscard, modifier = Modifier.fillMaxWidth()) { Text("Discard", color = colors.bad) }
    }
}

@Composable
private fun TranscriptLine(line: TranscriptSegment) {
    Column(modifier = Modifier.fillMaxWidth().padding(horizontal = YankSpace.s4, vertical = YankSpace.s3)) {
        Text(elapsed(line.startMs), fontSize = YankType.meta, color = LocalYankColors.current.text2)
        Text(line.text, fontSize = YankType.body, modifier = Modifier.padding(top = YankSpace.s1))
    }
}

@Composable
private fun UnfinishedRow(recording: UnfinishedRecording, divider: Boolean, ready: Boolean, onFinish: () -> Unit, onDiscard: () -> Unit) {
    val context = LocalContext.current
    GroupRow(
        title = DateFormat.getMediumDateFormat(context).format(Date(recording.startedAtMs)) + " " +
            DateFormat.getTimeFormat(context).format(Date(recording.startedAtMs)),
        value = elapsed(recording.durationMs),
        divider = divider,
        trailing = {
            Row {
                YankSecondaryButton(onClick = onFinish, enabled = ready) { Text("Write it down") }
                YankSecondaryButton(onClick = onDiscard) { Text("Delete") }
            }
        },
    )
}

@Composable
private fun Hint(text: String) {
    Text(
        text = text,
        fontSize = YankType.meta,
        color = LocalYankColors.current.text2,
        modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s2),
    )
}

private fun elapsed(ms: Long): String {
    val totalSeconds = (ms / MS_PER_SECOND).coerceAtLeast(0L)
    val hours = totalSeconds / (SECONDS_PER_MINUTE * MINUTES_PER_HOUR)
    val minutes = totalSeconds / SECONDS_PER_MINUTE % MINUTES_PER_HOUR
    val seconds = totalSeconds % SECONDS_PER_MINUTE
    return if (hours > 0) {
        String.format(Locale.ROOT, "%d:%02d:%02d", hours, minutes, seconds)
    } else {
        String.format(Locale.ROOT, "%d:%02d", minutes, seconds)
    }
}
