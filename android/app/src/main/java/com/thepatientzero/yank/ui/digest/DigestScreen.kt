// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.digest

import android.app.TimePickerDialog
import android.content.Context
import android.text.format.DateFormat
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.data.DigestSetting
import com.thepatientzero.yank.data.SavedRepository
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.digest.DigestBuilder
import com.thepatientzero.yank.digest.DigestCard
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankSwitch
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.launch
import java.util.Calendar

private val TOP_BAR_HEIGHT = 56.dp
private val TOP_BAR_SIDE = 48.dp
private const val MINUTES_PER_HOUR = 60

/**
 * The daily digest: what finished overnight, the meeting to-dos still open and what was saved in the last day, built on
 * this phone, plus when it should appear and whether it does.
 */
@Composable
fun DigestScreen(
    setting: DigestSetting,
    settingsStore: SettingsStore,
    builder: DigestBuilder,
    saved: SavedRepository,
    onOpenSaved: (String) -> Unit,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val colors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    var card by remember { mutableStateOf<DigestCard?>(null) }
    LaunchedEffect(Unit) { card = builder.build(System.currentTimeMillis()) }

    Column(modifier = Modifier.fillMaxSize().background(colors.group).statusBarsPadding()) {
        Row(
            modifier = Modifier.fillMaxWidth().height(TOP_BAR_HEIGHT).padding(horizontal = YankSpace.s2),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back") }
            }
            Text(
                text = "Daily digest",
                fontSize = YankType.body,
                fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center,
                modifier = Modifier.weight(1f),
            )
            Spacer(modifier = Modifier.width(TOP_BAR_SIDE))
        }
        Column(modifier = Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
            val current = card
            when {
                current == null -> Unit
                current.isEmpty -> Text(
                    text = "Nothing yet today. Agent runs that finish, meeting to-dos and new saves show up here.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                    modifier = Modifier.padding(YankSpace.s4),
                )
                else -> {
                    val rows = current.runs + current.meetings
                    if (rows.isNotEmpty()) {
                        GroupTitle("This morning")
                        GroupCard {
                            rows.forEachIndexed { index, row ->
                                GroupRow(
                                    title = row.title,
                                    value = row.meta,
                                    divider = index < rows.lastIndex,
                                    onClick = row.meetingId?.let { id -> { onOpenSaved(id) } },
                                )
                            }
                        }
                    }
                    if (current.todos.isNotEmpty()) {
                        GroupTitle("To do from meetings")
                        GroupCard {
                            current.todos.forEachIndexed { index, todo ->
                                GroupRow(
                                    title = todo.text,
                                    subtitle = todo.meetingName,
                                    divider = index < current.todos.lastIndex,
                                    onClick = { onOpenSaved(todo.meetingId) },
                                    trailing = {
                                        Checkbox(
                                            checked = false,
                                            onCheckedChange = {
                                                scope.launch {
                                                    saved.setTodoDone(todo.meetingId, todo.todoId, true)
                                                    card = builder.build(System.currentTimeMillis())
                                                }
                                            },
                                        )
                                    },
                                )
                            }
                        }
                    }
                    if (current.recent.isNotEmpty()) {
                        GroupTitle("Saved in the last day")
                        GroupCard {
                            current.recent.forEachIndexed { index, item ->
                                GroupRow(
                                    title = item.name,
                                    divider = index < current.recent.lastIndex,
                                    showChevron = true,
                                    onClick = { onOpenSaved(item.id) },
                                )
                            }
                        }
                    }
                }
            }
            GroupTitle("When")
            GroupCard {
                GroupRow(
                    title = "Show it every day",
                    trailing = {
                        YankSwitch(
                            checked = setting.enabled,
                            onCheckedChange = { settingsStore.setDigest(setting.copy(enabled = it)) },
                        )
                    },
                )
                GroupRow(
                    title = "Time",
                    value = timeLabel(context, setting.minutes),
                    showChevron = true,
                    divider = false,
                    onClick = {
                        TimePickerDialog(
                            context,
                            { _, hour, minute -> settingsStore.setDigest(setting.copy(minutes = hour * MINUTES_PER_HOUR + minute)) },
                            setting.minutes / MINUTES_PER_HOUR,
                            setting.minutes % MINUTES_PER_HOUR,
                            DateFormat.is24HourFormat(context),
                        ).show()
                    },
                )
            }
            Text(
                text = "Your phone builds this itself from what has synced. From that time it shows a card at the top of your clips until you close it, and one notification.",
                fontSize = YankType.meta,
                color = colors.text2,
                modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s2),
            )
            Spacer(modifier = Modifier.height(YankSpace.s6))
        }
    }
}

private fun timeLabel(context: Context, minutes: Int): String {
    val calendar = Calendar.getInstance().apply {
        set(Calendar.HOUR_OF_DAY, minutes / MINUTES_PER_HOUR)
        set(Calendar.MINUTE, minutes % MINUTES_PER_HOUR)
    }
    return DateFormat.getTimeFormat(context).format(calendar.time)
}
