// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime.typing

import android.os.SystemClock
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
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
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.changedToUpIgnoreConsumed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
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
import java.util.Locale
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private val KEY_ROW_HEIGHT = 44.dp
private val KEY_GAP = 5.dp
private val EDGE = 4.dp
private val STRIP_HEIGHT = 44.dp
private val KEY_ICON = 20.dp
private const val REPEAT_DELAY_MS = 400L
private const val REPEAT_INTERVAL_MS = 55L
private const val PRESSED_ALPHA = 0.6f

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
                KeyPlane.LETTERS -> LetterBlock(typing, tap)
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

/** A letter key held down: the characters it offers and the one the finger is over. */
private data class Held(val key: Char, val options: List<String>, val selected: Int)

/**
 * The three letter rows. One gesture covers all the keys so a touch can become a tap (typed when the finger lifts), a hold (the
 * accents the key carries) or a swipe (a word drawn across the keys).
 */
@Composable
private fun LetterBlock(typing: TypingController, tap: () -> Unit) {
    val language = typing.language
    val rows = language.rows
    val capital = typing.shift != ShiftState.OFF
    val colors = LocalYankColors.current
    val density = LocalDensity.current
    val bounds = remember(language) { HashMap<Char, Rect>() }
    var origin by remember { mutableStateOf(Offset.Zero) }
    var blockWidth by remember { mutableFloatStateOf(0f) }
    var pressed by remember(language) { mutableStateOf<Char?>(null) }
    var trail by remember(language) { mutableStateOf<List<Offset>>(emptyList()) }
    var held by remember(language) { mutableStateOf<Held?>(null) }
    val optionCell = with(density) { OPTION_CELL.toPx() }
    val units = maxOf(rows[0].length, rows[1].length)
    val sideOfSecond = (units - rows[1].length) / 2f
    val sideOfThird = (units - rows[2].length) / 2f
    val currentTap by rememberUpdatedState(tap)
    val capitalNow by rememberUpdatedState(capital)

    Box(
        modifier = Modifier
            .fillMaxWidth()
            .onGloballyPositioned {
                origin = it.positionInRoot()
                blockWidth = it.size.width.toFloat()
            }
            .pointerInput(language) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val start = down.position + origin
                    val key = keyAt(bounds, start) ?: return@awaitEachGesture
                    val keyRect = bounds.getValue(key)
                    val holdAt = down.uptimeMillis + HOLD_MS
                    val path = arrayListOf(start)
                    var swiping = false
                    var alternates: List<String>? = null
                    var selected = 0
                    pressed = key
                    while (true) {
                        val wait = holdAt - SystemClock.uptimeMillis()
                        val event = if (!swiping && alternates == null && wait > 0) {
                            withTimeoutOrNull(wait) { awaitPointerEvent() }
                        } else {
                            awaitPointerEvent()
                        }
                        if (event == null) {
                            alternates = language.holds(if (capitalNow) key.uppercaseChar() else key)
                            if (alternates.size > 1) held = Held(key, alternates, 0)
                            continue
                        }
                        val change = event.changes.firstOrNull { it.id == down.id } ?: break
                        if (change.changedToUpIgnoreConsumed()) {
                            val choice = alternates?.takeIf { it.size > 1 }
                            when {
                                swiping -> typing.swiped(path, bounds.mapValues { it.value.center }, keyRect.width)
                                choice != null -> {
                                    currentTap()
                                    typing.type(choice[selected])
                                }
                                else -> {
                                    currentTap()
                                    typing.type(key.toString())
                                }
                            }
                            break
                        }
                        if (!change.pressed) break
                        val point = change.position + origin
                        path += point
                        val choices = alternates
                        if (choices != null && choices.size > 1) {
                            val left = optionsLeft(keyRect, choices.size, optionCell, origin.x, blockWidth)
                            selected = ((point.x - left) / optionCell).toInt().coerceIn(0, choices.size - 1)
                            held = Held(key, choices, selected)
                            change.consume()
                        } else if (!swiping && hypot(point.x - start.x, point.y - start.y) > keyRect.width * SWIPE_START) {
                            swiping = true
                            pressed = null
                        }
                        if (swiping) {
                            trail = path.toList()
                            change.consume()
                        }
                    }
                    pressed = null
                    trail = emptyList()
                    held = null
                }
            }
            .drawWithContent {
                drawContent()
                if (trail.size > 1) {
                    val line = Path()
                    trail.forEachIndexed { index, point ->
                        val local = point - origin
                        if (index == 0) line.moveTo(local.x, local.y) else line.lineTo(local.x, local.y)
                    }
                    drawPath(
                        path = line,
                        color = colors.accent,
                        alpha = TRAIL_ALPHA,
                        style = Stroke(width = TRAIL_WIDTH.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round),
                    )
                }
            },
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(KEY_GAP)) {
            Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
                for (letter in rows[0]) LetterKey(letter, capital, pressed == letter, bounds)
            }
            Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
                if (sideOfSecond > 0f) Spacer(sideOfSecond)
                for (letter in rows[1]) LetterKey(letter, capital, pressed == letter, bounds)
                if (sideOfSecond > 0f) Spacer(sideOfSecond)
            }
            Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP), modifier = Modifier.fillMaxWidth()) {
                IconKey(
                    icon = if (typing.shift == ShiftState.LOCKED) Icons.Outlined.KeyboardCapslock else Icons.Outlined.ArrowUpward,
                    description = "Shift",
                    weight = sideOfThird,
                    highlighted = typing.shift != ShiftState.OFF,
                ) { tap(); typing.toggleShift() }
                for (letter in rows[2]) LetterKey(letter, capital, pressed == letter, bounds)
                BackspaceKey(typing, sideOfThird)
            }
        }
        held?.let { current ->
            val keyRect = bounds[current.key] ?: return@let
            val left = optionsLeft(keyRect, current.options.size, optionCell, origin.x, blockWidth)
            Row(
                modifier = Modifier
                    .offset { IntOffset((left - origin.x).roundToInt(), (keyRect.top - origin.y - optionCell * OPTION_HEIGHT_RATIO).roundToInt()) }
                    .background(MaterialTheme.colorScheme.surface, RoundedCornerShape(YankRadius.keyboardKey)),
            ) {
                current.options.forEachIndexed { index, option ->
                    Box(
                        modifier = Modifier
                            .size(OPTION_CELL, OPTION_CELL * OPTION_HEIGHT_RATIO)
                            .background(
                                if (index == current.selected) colors.accent else Color.Transparent,
                                RoundedCornerShape(YankRadius.keyboardKey),
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = option,
                            fontSize = YankType.title,
                            color = if (index == current.selected) colors.accentInk else MaterialTheme.colorScheme.onSurface,
                        )
                    }
                }
            }
        }
    }
}

/** A letter key's look. The gesture on the block does the touching; the key only reports where it is. */
@Composable
private fun RowScope.LetterKey(letter: Char, capital: Boolean, pressed: Boolean, bounds: MutableMap<Char, Rect>) {
    val colors = LocalYankColors.current
    val reduceMotion = LocalReduceMotion.current
    val shown = if (capital) letter.uppercase() else letter.toString()
    Surface(
        shape = RoundedCornerShape(YankRadius.keyboardKey),
        color = colors.keyboardKey.copy(alpha = LIGHT_KEY_ALPHA),
        modifier = Modifier
            .weight(1f)
            .height(KEY_ROW_HEIGHT)
            .onGloballyPositioned { bounds[letter] = it.boundsInRoot() }
            .graphicsLayer { alpha = if (pressed && !reduceMotion) PRESSED_ALPHA else 1f }
            .semantics { contentDescription = shown },
    ) {
        Box(contentAlignment = Alignment.Center, modifier = Modifier.fillMaxSize()) {
            Text(shown, fontSize = YankType.title, color = MaterialTheme.colorScheme.onSurface)
        }
    }
}

/** Where the held key's choices start, in root coordinates: centred over the key and kept inside the keyboard. */
private fun optionsLeft(key: Rect, count: Int, cell: Float, blockLeft: Float, blockWidth: Float): Float =
    (key.center.x - count * cell / 2f).coerceIn(blockLeft, max(blockLeft, blockLeft + blockWidth - count * cell))

/** The letter key under [point], or the nearest one when the finger is in a gap, as long as it is close. */
private fun keyAt(bounds: Map<Char, Rect>, point: Offset): Char? {
    bounds.entries.firstOrNull { point.x >= it.value.left && point.x <= it.value.right && point.y >= it.value.top && point.y <= it.value.bottom }
        ?.let { return it.key }
    val nearest = bounds.minByOrNull { hypot(it.value.center.x - point.x, it.value.center.y - point.y) } ?: return null
    val reach = nearest.value.width * NEAR_KEY
    return nearest.key.takeIf { hypot(nearest.value.center.x - point.x, nearest.value.center.y - point.y) <= reach }
}

private val OPTION_CELL = 40.dp
private const val OPTION_HEIGHT_RATIO = 1.2f
private const val HOLD_MS = 300L
private const val SWIPE_START = 0.9f
private const val NEAR_KEY = 0.9f
private const val TRAIL_ALPHA = 0.7f
private val TRAIL_WIDTH = 4.dp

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
            TextKey("123", weight = 1.3f) { tap(); typing.showPlane(KeyPlane.NUMBERS) }
        } else {
            TextKey("ABC", weight = 1.3f) { tap(); typing.showPlane(KeyPlane.LETTERS) }
        }
        if (typing.languageCount > 1) {
            TextKey(typing.language.code.uppercase(), weight = 1f) { tap(); typing.cycleLanguage() }
        }
        IconKey(Icons.Outlined.Keyboard, "Switch keyboard", weight = 1f) { tap(); onSwitchKeyboard() }
        IconKey(
            icon = Icons.Outlined.Mic,
            description = if (dictation.state is DictationState.Listening) "Finish dictation" else "Dictate",
            weight = 1f,
            highlighted = dictation.state is DictationState.Listening,
        ) { tap(); dictation.toggle() }
        CharKey(",", false) { tap(); typing.punctuation(",") }
        TextKey("space", weight = 2.6f, light = true) { tap(); typing.space() }
        if (!typing.language.hasApostropheKey || typing.plane != KeyPlane.LETTERS) {
            CharKey("'", false) { tap(); typing.type("'") }
        }
        CharKey(".", false) { tap(); typing.punctuation(".") }
        IconKey(Icons.AutoMirrored.Outlined.KeyboardReturn, "Enter", weight = 1.3f) { tap(); typing.enter() }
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
private fun RowScope.BackspaceKey(typing: TypingController, weight: Float = BACKSPACE_WEIGHT) {
    val view = LocalView.current
    KeyBase(weight = weight, description = "Delete", repeat = true, onPress = { performYankHaptic(view, YankHaptic.TAP); typing.backspace() }) {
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
private const val BACKSPACE_WEIGHT = 1.5f
