// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.outlined.ArrowUpward
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentPaste
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.KeyboardCapslock
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.speech.DictationSession
import com.thepatientzero.yank.speech.DictationState
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.Locale

private val KEY_ROW_HEIGHT = 44.dp
private val KEY_GAP = 5.dp
private val EDGE = 4.dp
private val STRIP_HEIGHT = 44.dp
private val KEY_ICON = 20.dp
private const val REPEAT_DELAY_MS = 400L
private const val REPEAT_INTERVAL_MS = 55L
private const val PRESSED_ALPHA = 0.6f

private val LETTER_ROWS = listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")
private val NUMBER_ROWS = listOf("1234567890", "-/:;()$&@\"", ".,?!'")
private val SYMBOL_ROWS = listOf("[]{}#%^*+=", "_\\|~<>€£¥•", ".,?!'")
private val PUNCTUATION = setOf('.', ',', '?', '!', ';', ':')

/**
 * The typing keyboard: letters, numbers and symbols, a strip of suggestions, and a mic key for dictation. [onShowClips] goes
 * to the clip lists the keyboard had before it could type.
 */
@Composable
internal fun TypingKeyboardPanel(
    typing: TypingController,
    dictation: DictationSession,
    onShowClips: () -> Unit,
    onSwitchKeyboard: () -> Unit,
    onOpenSetup: () -> Unit,
) {
    val view = LocalView.current
    val tap = { performYankHaptic(view, YankHaptic.TAP) }
    Column(modifier = Modifier.fillMaxWidth().padding(horizontal = EDGE)) {
        Strip(typing, dictation, onShowClips, onOpenSetup, tap)
        Column(verticalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.padding(top = KEY_GAP, bottom = EDGE)) {
            when (typing.plane) {
                KeyPlane.LETTERS -> LetterRows(typing, tap)
                KeyPlane.NUMBERS -> SymbolRows(NUMBER_ROWS, "#+=", KeyPlane.SYMBOLS, typing, tap)
                KeyPlane.SYMBOLS -> SymbolRows(SYMBOL_ROWS, "123", KeyPlane.NUMBERS, typing, tap)
            }
            BottomRow(typing, dictation, onSwitchKeyboard, tap)
        }
    }
}

@Composable
private fun Strip(
    typing: TypingController,
    dictation: DictationSession,
    onShowClips: () -> Unit,
    onOpenSetup: () -> Unit,
    tap: () -> Unit,
) {
    val colors = LocalYankColors.current
    Row(
        modifier = Modifier.fillMaxWidth().height(STRIP_HEIGHT),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        when (val state = dictation.state) {
            is DictationState.Listening -> {
                Box(modifier = Modifier.weight(1f).fillMaxHeight().padding(horizontal = YankSpace.s3), contentAlignment = Alignment.CenterStart) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth(state.level.coerceIn(0.04f, 1f))
                            .height(KEY_GAP)
                            .background(colors.accent, RoundedCornerShape(KEY_GAP)),
                    )
                    Text("Listening. Tap the mic to finish.", fontSize = YankType.meta, color = colors.text2, modifier = Modifier.padding(top = YankSpace.s4))
                }
                StripIcon(Icons.Outlined.Close, "Cancel dictation") { tap(); dictation.cancel() }
            }
            DictationState.Working -> Text(
                text = "Writing it down…",
                fontSize = YankType.meta,
                color = colors.text2,
                modifier = Modifier.weight(1f).padding(horizontal = YankSpace.s3),
            )
            is DictationState.Notice -> {
                Text(
                    text = state.message,
                    fontSize = YankType.meta,
                    color = colors.text2,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).padding(horizontal = YankSpace.s3),
                )
                if (state.needsSetup) {
                    TextButton(onClick = { dictation.dismissNotice(); onOpenSetup() }) {
                        Text("Open Yank", fontSize = YankType.meta, fontWeight = FontWeight.SemiBold, color = colors.accentText)
                    }
                } else {
                    StripIcon(Icons.Outlined.Close, "Dismiss") { dictation.dismissNotice() }
                }
            }
            DictationState.Idle -> {
                StripIcon(Icons.Outlined.ContentPaste, "Clips and saved items") { tap(); onShowClips() }
                val words = typing.suggestions
                for (index in 0 until SUGGESTION_SLOTS) {
                    val word = words.getOrNull(index)
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxHeight()
                            .clickable(enabled = word != null) { word?.let { tap(); typing.choose(it) } },
                        contentAlignment = Alignment.Center,
                    ) {
                        if (word != null) {
                            Text(
                                text = word,
                                fontSize = YankType.body,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(horizontal = YankSpace.s2),
                            )
                        }
                    }
                }
            }
        }
    }
}

private const val SUGGESTION_SLOTS = 3

@Composable
private fun StripIcon(icon: ImageVector, description: String, onClick: () -> Unit) {
    Box(
        modifier = Modifier.size(STRIP_HEIGHT).clickable(onClick = onClick).semantics { contentDescription = description },
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = null, tint = LocalYankColors.current.text2, modifier = Modifier.size(KEY_ICON))
    }
}

@Composable
private fun LetterRows(typing: TypingController, tap: () -> Unit) {
    val capital = typing.shift != ShiftState.OFF
    Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
        for (letter in LETTER_ROWS[0]) CharKey(letter.toString(), capital) { tap(); typing.type(letter.toString()) }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
        Spacer(0.5f)
        for (letter in LETTER_ROWS[1]) CharKey(letter.toString(), capital) { tap(); typing.type(letter.toString()) }
        Spacer(0.5f)
    }
    Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
        IconKey(
            icon = if (typing.shift == ShiftState.LOCKED) Icons.Outlined.KeyboardCapslock else Icons.Outlined.ArrowUpward,
            description = "Shift",
            weight = 1.5f,
            highlighted = typing.shift != ShiftState.OFF,
        ) { tap(); typing.toggleShift() }
        for (letter in LETTER_ROWS[2]) CharKey(letter.toString(), capital) { tap(); typing.type(letter.toString()) }
        BackspaceKey(typing)
    }
}

@Composable
private fun SymbolRows(rows: List<String>, switchLabel: String, switchTo: KeyPlane, typing: TypingController, tap: () -> Unit) {
    for (index in 0..1) {
        Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
            for (character in rows[index]) CharKey(character.toString(), false) { tap(); typing.type(character.toString()) }
        }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
        TextKey(switchLabel, weight = 1.5f) { tap(); typing.showPlane(switchTo) }
        for (character in rows[2]) CharKey(character.toString(), false) {
            tap()
            if (character in PUNCTUATION) typing.punctuation(character.toString()) else typing.type(character.toString())
        }
        BackspaceKey(typing)
    }
}

@Composable
private fun BottomRow(typing: TypingController, dictation: DictationSession, onSwitchKeyboard: () -> Unit, tap: () -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
        if (typing.plane == KeyPlane.LETTERS) {
            TextKey("123", weight = 1.4f) { tap(); typing.showPlane(KeyPlane.NUMBERS) }
        } else {
            TextKey("ABC", weight = 1.4f) { tap(); typing.showPlane(KeyPlane.LETTERS) }
        }
        IconKey(Icons.Outlined.Keyboard, "Switch keyboard", weight = 1f) { tap(); onSwitchKeyboard() }
        IconKey(
            icon = Icons.Outlined.Mic,
            description = if (dictation.state is DictationState.Listening) "Finish dictation" else "Dictate",
            weight = 1f,
            highlighted = dictation.state is DictationState.Listening,
        ) { tap(); dictation.toggle() }
        CharKey(",", false) { tap(); typing.punctuation(",") }
        TextKey("space", weight = 3.4f, light = true) { tap(); typing.space() }
        CharKey(".", false) { tap(); typing.punctuation(".") }
        IconKey(Icons.AutoMirrored.Outlined.KeyboardReturn, "Enter", weight = 1.4f) { tap(); typing.enter() }
    }
}

@Composable
private fun RowScope.Spacer(weight: Float) {
    Box(modifier = Modifier.weight(weight))
}

@Composable
private fun RowScope.CharKey(label: String, capital: Boolean, onPress: () -> Unit) {
    val shown = if (capital) label.uppercase(Locale.ROOT) else label
    KeyBase(weight = 1f, description = shown, onPress = onPress, light = true) {
        Text(shown, fontSize = YankType.title, color = MaterialTheme.colorScheme.onSurface)
    }
}

@Composable
private fun RowScope.TextKey(label: String, weight: Float, light: Boolean = false, onPress: () -> Unit) {
    KeyBase(weight = weight, description = label, onPress = onPress, light = light) {
        Text(label, fontSize = YankType.meta, fontWeight = FontWeight.Medium, color = MaterialTheme.colorScheme.onSurface, textAlign = TextAlign.Center)
    }
}

@Composable
private fun RowScope.IconKey(icon: ImageVector, description: String, weight: Float, highlighted: Boolean = false, onPress: () -> Unit) {
    KeyBase(weight = weight, description = description, onPress = onPress, highlighted = highlighted) {
        Icon(icon, contentDescription = null, tint = MaterialTheme.colorScheme.onSurface, modifier = Modifier.size(KEY_ICON))
    }
}

@Composable
private fun RowScope.BackspaceKey(typing: TypingController) {
    val view = LocalView.current
    KeyBase(weight = 1.5f, description = "Delete", repeat = true, onPress = { performYankHaptic(view, YankHaptic.TAP); typing.backspace() }) {
        Icon(Icons.AutoMirrored.Outlined.Backspace, contentDescription = null, tint = MaterialTheme.colorScheme.onSurface, modifier = Modifier.size(KEY_ICON))
    }
}

/** A key that acts the moment a finger lands, as typing needs, and optionally repeats while held. */
@Composable
private fun RowScope.KeyBase(
    weight: Float,
    description: String,
    onPress: () -> Unit,
    light: Boolean = false,
    highlighted: Boolean = false,
    repeat: Boolean = false,
    content: @Composable () -> Unit,
) {
    val colors = LocalYankColors.current
    val reduceMotion = LocalReduceMotion.current
    val scope = rememberCoroutineScope()
    val action by rememberUpdatedState(onPress)
    var pressed by remember { mutableStateOf(false) }
    val container = when {
        highlighted -> colors.accentSoft.compositeOver(colors.keyboardKey)
        light -> colors.keyboardKey.copy(alpha = LIGHT_KEY_ALPHA)
        else -> colors.keyboardKey
    }
    Surface(
        shape = RoundedCornerShape(YankRadius.keyboardKey),
        color = container,
        modifier = Modifier
            .weight(weight)
            .height(KEY_ROW_HEIGHT)
            .graphicsLayer { alpha = if (pressed && !reduceMotion) PRESSED_ALPHA else 1f }
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) {
                        awaitFirstDown(requireUnconsumed = false)
                        pressed = true
                        action()
                        val repeating = if (repeat) {
                            scope.launch {
                                delay(REPEAT_DELAY_MS)
                                while (isActive) {
                                    action()
                                    delay(REPEAT_INTERVAL_MS)
                                }
                            }
                        } else {
                            null
                        }
                        waitForUpOrCancellation()
                        repeating?.cancel()
                        pressed = false
                    }
                }
            }
            .semantics {
                role = Role.Button
                contentDescription = description
                onClick {
                    action()
                    true
                }
            },
    ) {
        Box(contentAlignment = Alignment.Center, modifier = Modifier.fillMaxHeight().fillMaxWidth()) { content() }
    }
}

private const val LIGHT_KEY_ALPHA = 0.55f
