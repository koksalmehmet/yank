// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.speech

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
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
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.speech.DictationSession
import com.thepatientzero.yank.speech.DictationState
import com.thepatientzero.yank.speech.SpeechRuntime
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.sync.TypedTextPath
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.launch

private val TOP_BAR_HEIGHT = 56.dp
private val TOP_BAR_SIDE = 48.dp
private val TALK_KEY_SIZE = 96.dp
private val TALK_ICON_SIZE = 36.dp

/**
 * Type on a computer: the phone is the microphone. Hold the key, say it, read what was heard and send it. The words go to
 * the chosen computer as a short-lived notice, and that computer types them only when its own setting allows.
 */
@Composable
fun TypeOnScreen(
    syncState: SyncUiState,
    syncEngine: SyncEngine,
    speech: SpeechRuntime,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val colors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    val computers = typeOnComputers(syncState.devices)
    var chosenId by remember { mutableStateOf<String?>(null) }
    var choosing by remember { mutableStateOf(false) }
    val chosen = computers.firstOrNull { it.idHex == chosenId } ?: computers.firstOrNull()
    var heard by remember { mutableStateOf("") }
    var status by remember { mutableStateOf<String?>(null) }
    var sending by remember { mutableStateOf(false) }
    DisposableEffect(syncEngine) {
        syncEngine.startLanBrowse()
        onDispose { syncEngine.stopLanBrowse() }
    }
    val session = remember {
        DictationSession(
            context = context,
            speech = speech,
            scope = scope,
            packageName = { null },
            deliver = { text ->
                heard = if (heard.isBlank()) text else "${heard.trimEnd()} $text"
                status = null
                true
            },
        )
    }

    Column(modifier = Modifier.fillMaxSize().background(colors.canvas).statusBarsPadding()) {
        Row(
            modifier = Modifier.fillMaxWidth().height(TOP_BAR_HEIGHT).padding(horizontal = YankSpace.s2),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                IconButton(onClick = {
                    session.cancel()
                    onBack()
                }) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back") }
            }
            Text(
                text = "Type on a computer",
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
                modifier = Modifier.weight(1f),
            )
            Spacer(modifier = Modifier.width(TOP_BAR_SIDE))
        }
        Column(modifier = Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
            SpeechModelSetup(speech.models)
            when {
                !syncState.connected -> Hint("Turn on sync first. Your computer has to be one of your devices.")
                computers.isEmpty() -> Hint("No computer is paired yet. Add one under Devices.")
                else -> {
                    Spacer(modifier = Modifier.height(YankSpace.s4))
                    GroupCard {
                        GroupRow(title = "Typing on", value = chosen?.name.orEmpty(), showChevron = true, divider = false, onClick = { choosing = true })
                    }
                    Hint("On that computer, turn on \"Let my phones type here\" in its settings. Until then it ignores this.")
                    Spacer(modifier = Modifier.height(YankSpace.s4))
                    TalkKey(session)
                    StateLine(session.state)
                    Column(modifier = Modifier.padding(horizontal = YankSpace.s4)) {
                        YankField(
                            label = "What will be typed",
                            value = heard,
                            onValueChange = { heard = it },
                            singleLine = false,
                            placeholder = "Hold the microphone and speak.",
                        )
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(horizontal = YankSpace.s4, vertical = YankSpace.s3),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        YankSecondaryButton(onClick = { heard = ""; status = null }, enabled = heard.isNotEmpty()) { Text("Clear") }
                        Spacer(modifier = Modifier.weight(1f))
                        YankButton(
                            enabled = heard.isNotBlank() && chosen != null && !sending,
                            onClick = {
                                val target = chosen ?: return@YankButton
                                sending = true
                                scope.launch {
                                    val path = try {
                                        syncEngine.sendTypedText(target.idHex, heard.trim())
                                    } finally {
                                        sending = false
                                    }
                                    status = when (path) {
                                        TypedTextPath.Network -> "Sent to ${target.name}."
                                        TypedTextPath.NextSync -> "Sent to ${target.name}. It types when it next syncs."
                                        TypedTextPath.NotSent -> "Sync is off."
                                    }
                                    if (path != TypedTextPath.NotSent) heard = ""
                                }
                            },
                        ) { Text("Send") }
                    }
                    status?.let { Hint(it) }
                }
            }
        }
    }
    if (choosing) {
        TypeOnSheet(
            computers = computers,
            selectedId = chosen?.idHex,
            offerPhone = false,
            onChoose = { id ->
                chosenId = id
                choosing = false
            },
            onDismiss = { choosing = false },
        )
    }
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

@Composable
private fun StateLine(state: DictationState) {
    val colors = LocalYankColors.current
    val line = when (state) {
        is DictationState.Listening -> "Listening. Let go when you are done."
        DictationState.Working -> "Writing it down…"
        is DictationState.Notice -> state.message
        DictationState.Idle -> "Hold to speak"
    }
    Text(
        text = line,
        fontSize = YankType.meta,
        color = if (state is DictationState.Notice) colors.bad else colors.text2,
        textAlign = TextAlign.Center,
        modifier = Modifier.fillMaxWidth().padding(horizontal = YankSpace.s4, vertical = YankSpace.s2),
    )
}

/** A key held down while speaking: recording starts when the finger lands and ends when it lifts. */
@Composable
private fun TalkKey(session: DictationSession) {
    val colors = LocalYankColors.current
    val current by rememberUpdatedState(session)
    val listening = session.state is DictationState.Listening
    Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        Surface(
            shape = CircleShape,
            color = if (listening) colors.highlight else colors.fill,
            modifier = Modifier
                .size(TALK_KEY_SIZE)
                .pointerInput(Unit) {
                    awaitPointerEventScope {
                        while (true) {
                            awaitFirstDown(requireUnconsumed = false)
                            current.dismissNotice()
                            current.begin()
                            waitForUpOrCancellation()
                            current.end()
                        }
                    }
                },
        ) {
            Box(contentAlignment = Alignment.Center, modifier = Modifier.fillMaxSize()) {
                Icon(
                    imageVector = Icons.Outlined.Mic,
                    contentDescription = "Hold to speak",
                    tint = if (listening) colors.ink else colors.text2,
                    modifier = Modifier.size(TALK_ICON_SIZE),
                )
            }
        }
    }
}
