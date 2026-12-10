// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.saved

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Intent
import android.media.MediaPlayer
import android.util.Log
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Pause
import androidx.compose.material.icons.outlined.PlayArrow
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SavedRepository
import com.thepatientzero.yank.data.SavedRowWords
import com.thepatientzero.yank.speech.PcmFile
import com.thepatientzero.yank.speech.hasMicrophonePermission
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.IOException

private const val VOICE_TAG = "YankVoiceScreens"
private const val PLAYBACK_TICK_MS = 250L
private val BUTTON_ICON = 18.dp
private val BIG_MIC = 56.dp

@Composable
internal fun VoiceScreen(item: SavedItemEntity, saved: SavedRepository, syncEngine: SyncEngine, onBack: () -> Unit) {
    val context = LocalContext.current
    val record = item.record()
    val colors = LocalYankColors.current
    val transcript = record?.voiceTranscript
    val menu = rememberCommonItemMenu(item, saved, "this voice memo", onBack) { dismiss ->
        transcript?.let { text ->
            DropdownMenuItem(text = { Text("Copy the text") }, onClick = { dismiss(); copyText(context, text) })
            DropdownMenuItem(text = { Text("Share the text") }, onClick = { dismiss(); shareText(context, text) })
        }
    }

    ScreenFrame(title = item.name, onBack = onBack, menu = menu) {
        Column(
            modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).navigationBarsPadding().padding(horizontal = YankSpace.s4),
        ) {
            Text(timeLabel(context, item.createdAtMs), fontSize = YankType.meta, color = colors.text2, modifier = Modifier.padding(top = YankSpace.s3))
            RecordingPlayer(item, saved, syncEngine, record?.audioMime?.takeIf { it.isNotBlank() } ?: MIME_ANY, record?.durationMs ?: 0L)
            if (transcript != null) {
                SectionLabel("What was said")
                SelectionContainer { Text(transcript, fontSize = YankType.body) }
            } else {
                Text(
                    "No text yet. It is written down when a speech model is installed, under Dictation, or when your provider is on for speech.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                    modifier = Modifier.padding(top = YankSpace.s4),
                )
            }
            Spacer(modifier = Modifier.height(YankSpace.s6))
        }
    }
}

@Composable
internal fun RecordingPlayer(item: SavedItemEntity, saved: SavedRepository, syncEngine: SyncEngine, mimeType: String, durationMs: Long) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current
    var onPhone by remember(item.id, item.updatedAtMs) { mutableStateOf(saved.files.exists(item.id, SavedRecord.FILE_CONTENT)) }
    var busy by remember(item.id) { mutableStateOf(false) }
    var message by remember(item.id) { mutableStateOf<String?>(null) }
    var playing by remember(item.id) { mutableStateOf(false) }
    var positionMs by remember(item.id) { mutableLongStateOf(0L) }
    var player by remember(item.id) { mutableStateOf<MediaPlayer?>(null) }

    DisposableEffect(item.id) {
        onDispose {
            player?.release()
            player = null
        }
    }
    LaunchedEffect(playing) {
        while (playing) {
            player?.let { positionMs = it.currentPosition.toLong() }
            delay(PLAYBACK_TICK_MS)
        }
    }

    fun fetch() {
        scope.launch {
            busy = true
            message = null
            try {
                syncEngine.downloadSavedFile(item.id, SavedRecord.FILE_CONTENT)
                onPhone = saved.files.exists(item.id, SavedRecord.FILE_CONTENT)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(VOICE_TAG, "Could not fetch the recording: ${error.message}")
                message = "Could not get the recording. Try again when you are online."
            } finally {
                busy = false
            }
        }
    }

    fun send(action: String) {
        val file = saved.files.fileFor(item.id, SavedRecord.FILE_CONTENT)
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = if (action == Intent.ACTION_VIEW) {
            Intent(Intent.ACTION_VIEW).setDataAndType(uri, mimeType)
        } else {
            Intent.createChooser(Intent(Intent.ACTION_SEND).setType(mimeType).putExtra(Intent.EXTRA_STREAM, uri), null)
        }
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            context.startActivity(intent)
        } catch (error: ActivityNotFoundException) {
            Log.w(VOICE_TAG, "No app can handle the recording: ${error.message}")
            message = "No app on this phone opens this recording."
        }
    }

    fun play() {
        message = null
        val current = player
        if (current != null) {
            current.start()
            playing = true
            return
        }
        val file = saved.files.fileFor(item.id, SavedRecord.FILE_CONTENT)
        val created = MediaPlayer()
        try {
            created.setDataSource(file.path)
            created.setOnCompletionListener {
                playing = false
                positionMs = 0L
            }
            created.setOnErrorListener { failed, _, _ ->
                failed.release()
                player = null
                playing = false
                message = "This phone cannot play this recording. Open it in another app."
                true
            }
            created.prepare()
            created.start()
            player = created
            playing = true
        } catch (error: IOException) {
            cannotPlay(created, error)
        } catch (error: IllegalStateException) {
            cannotPlay(created, error)
        } catch (error: IllegalArgumentException) {
            cannotPlay(created, error)
        } catch (error: SecurityException) {
            cannotPlay(created, error)
        }
    }

    private fun cannotPlay(created: MediaPlayer, error: Exception) {
        Log.w(VOICE_TAG, "Could not play the recording: ${error.message}")
        created.release()
        message = "This phone cannot play this recording. Open it in another app."
    }

    fun pause() {
        player?.pause()
        playing = false
    }

    if (onPhone) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(top = YankSpace.s3),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
        ) {
            YankButton(onClick = { if (playing) pause() else play() }) {
                Icon(
                    imageVector = if (playing) Icons.Outlined.Pause else Icons.Outlined.PlayArrow,
                    contentDescription = null,
                    modifier = Modifier.size(BUTTON_ICON),
                )
                Spacer(modifier = Modifier.width(YankSpace.s2))
                Text(if (playing) "Pause" else "Play")
            }
            Text("${SavedRowWords.clock(positionMs)} / ${SavedRowWords.clock(durationMs)}", fontSize = YankType.meta, color = colors.text2)
        }
        LinearProgressIndicator(
            progress = { if (durationMs > 0L) (positionMs.toFloat() / durationMs).coerceIn(0f, 1f) else 0f },
            modifier = Modifier.fillMaxWidth().padding(top = YankSpace.s3),
            color = colors.highlight,
            trackColor = colors.fill,
        )
        ActionRow("Open in another app" to { send(Intent.ACTION_VIEW) }, "Share" to { send(Intent.ACTION_SEND) })
    } else {
        Text("The recording is on your server, not on this phone yet.", color = colors.text2, modifier = Modifier.padding(top = YankSpace.s3))
        ActionRow((if (busy) "Getting it…" else "Get the recording") to { if (!busy) fetch() })
    }
    message?.let { Text(it, fontSize = YankType.meta, color = colors.bad, modifier = Modifier.padding(top = YankSpace.s3)) }
}

private sealed interface Recording {
    data object Idle : Recording
    data class Listening(val elapsedMs: Long, val level: Float) : Recording
    data object Saving : Recording
    data class Failed(val message: String) : Recording
}

@Composable
fun VoiceRecordScreen(onSaved: (String) -> Unit, onBack: () -> Unit) {
    val context = LocalContext.current
    val app = context.applicationContext as YankApplication
    val voice = app.voiceMemo
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current
    var micAllowed by remember { mutableStateOf(hasMicrophonePermission(context)) }
    val micLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted -> micAllowed = granted }
    var stage by remember { mutableStateOf<Recording>(Recording.Idle) }
    var stopRequested by remember { mutableStateOf(false) }
    var job by remember { mutableStateOf<Job?>(null) }
    var leaving by remember { mutableStateOf(false) }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { stopRequested = true }

    fun begin() {
        stopRequested = false
        job = scope.launch {
            stage = Recording.Listening(0L, 0f)
            try {
                val recording: PcmFile? = voice.record({ stopRequested }) { elapsed, level -> stage = Recording.Listening(elapsed, level) }
                when {
                    recording == null -> stage = Recording.Failed("The microphone is in use by another app.")
                    !voice.isWorthKeeping(recording) -> {
                        voice.discard(recording)
                        stage = Recording.Idle
                    }
                    else -> {
                        stage = Recording.Saving
                        val item = voice.save(recording)
                        app.syncEngine.requestBackgroundSync()
                        if (!leaving) onSaved(item.id)
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: IOException) {
                Log.w(VOICE_TAG, "Could not record or save the voice memo: ${error.message}")
                stage = Recording.Failed("The recording could not be saved. Is the phone full?")
            } catch (error: Exception) {
                Log.w(VOICE_TAG, "Could not record or save the voice memo: ${error.message}", error)
                stage = Recording.Failed("The recording could not be saved.")
            }
        }
    }

    fun leave() {
        leaving = true
        stopRequested = true
        scope.launch {
            job?.join()
            onBack()
        }
    }
    BackHandler { leave() }

    ScreenFrame(title = "Voice memo", onBack = ::leave) {
        Column(
            modifier = Modifier.fillMaxSize().navigationBarsPadding().padding(YankSpace.s5),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center,
        ) {
            Icon(Icons.Outlined.Mic, contentDescription = null, tint = colors.text2, modifier = Modifier.size(BIG_MIC))
            val current = stage
            Text(
                text = when (current) {
                    Recording.Idle -> if (micAllowed) "Tap to record." else "Yank needs the microphone to record."
                    is Recording.Listening -> SavedRowWords.clock(current.elapsedMs)
                    Recording.Saving -> "Saving…"
                    is Recording.Failed -> current.message
                },
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
                color = if (current is Recording.Failed) colors.bad else colors.text,
                modifier = Modifier.padding(top = YankSpace.s4),
            )
            if (current is Recording.Listening) {
                LinearProgressIndicator(
                    progress = { current.level },
                    modifier = Modifier.fillMaxWidth().padding(top = YankSpace.s4),
                    color = colors.highlight,
                    trackColor = colors.fill,
                )
            }
            Spacer(modifier = Modifier.height(YankSpace.s5))
            when {
                current is Recording.Listening -> YankButton(onClick = { stopRequested = true }) {
                    Icon(Icons.Outlined.Stop, contentDescription = null, modifier = Modifier.size(BUTTON_ICON))
                    Spacer(modifier = Modifier.width(YankSpace.s2))
                    Text("Stop and save")
                }
                current is Recording.Saving -> Unit
                !micAllowed -> YankSecondaryButton(onClick = { micLauncher.launch(Manifest.permission.RECORD_AUDIO) }) { Text("Allow the microphone") }
                else -> YankButton(onClick = { begin() }) {
                    Icon(Icons.Outlined.Mic, contentDescription = null, modifier = Modifier.size(BUTTON_ICON))
                    Spacer(modifier = Modifier.width(YankSpace.s2))
                    Text("Record")
                }
            }
        }
    }
}
