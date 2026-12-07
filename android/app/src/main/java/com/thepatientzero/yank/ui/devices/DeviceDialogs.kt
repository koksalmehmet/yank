// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import android.os.SystemClock
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.SyncDeviceEntry
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncRequestHeaders
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private const val HOLD_CONFIRM_DURATION_MS = 900L
private const val HOLD_TICK_MS = 16L
private const val HOLD_TEXT_SWITCH_PROGRESS = 0.5f
private const val COPY_FEEDBACK_MS = 2000L
private const val KEY_GROUP_SIZE = 3
internal const val RECOVERY_PASTE_PREFIX = "Yank recovery key for "

/** Edits, adds and removes the headers sent with every request to [address]. */
@Composable
internal fun RequestHeadersDialog(
    address: String,
    syncEngine: SyncEngine,
    onDismiss: () -> Unit,
) {
    val colors = LocalYankColors.current
    var names by remember(address) { mutableStateOf(syncEngine.requestHeaderNames(address)) }
    var editing by remember(address) { mutableStateOf<HeaderEdit?>(null) }
    var removeError by remember(address) { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Request headers") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s1)) {
                names.forEachIndexed { index, name ->
                    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            text = name,
                            fontSize = YankType.body,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        IconButton(onClick = { editing = HeaderEdit(index) }) {
                            Icon(Icons.Outlined.Edit, contentDescription = "Edit $name")
                        }
                        IconButton(
                            onClick = {
                                removeError = runCatching { syncEngine.removeRequestHeader(address, index) }
                                    .exceptionOrNull()
                                    ?.let { it.message ?: "Could not remove that header." }
                                names = syncEngine.requestHeaderNames(address)
                            },
                        ) {
                            Icon(Icons.Outlined.Delete, contentDescription = "Remove $name", tint = colors.bad)
                        }
                    }
                }
                Text(
                    text = "Sent with every request to this server.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
                removeError?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
            }
        },
        confirmButton = {
            TextButton(
                enabled = address.isNotBlank() && names.size < SyncRequestHeaders.MAX_COUNT,
                onClick = { editing = HeaderEdit(null) },
            ) {
                Text("Add header")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Done")
            }
        },
    )

    val edit = editing
    if (edit != null) {
        RequestHeaderDialog(
            index = edit.index,
            address = address,
            syncEngine = syncEngine,
            onSaved = {
                names = syncEngine.requestHeaderNames(address)
                editing = null
            },
            onDismiss = { editing = null },
        )
    }
}

private class HeaderEdit(val index: Int?)

@Composable
private fun RequestHeaderDialog(
    index: Int?,
    address: String,
    syncEngine: SyncEngine,
    onSaved: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = LocalYankColors.current
    var name by remember(index) {
        mutableStateOf(index?.let { syncEngine.requestHeaderAt(address, it) }?.name.orEmpty())
    }
    var value by remember(index) {
        mutableStateOf(index?.let { syncEngine.requestHeaderAt(address, it) }?.value.orEmpty())
    }
    var errorText by remember(index) { mutableStateOf<String?>(null) }
    AlertDialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text(if (index == null) "Add header" else "Edit header") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s3)) {
                YankField(
                    label = "Name",
                    value = name,
                    onValueChange = {
                        name = it
                        errorText = null
                    },
                )
                YankField(
                    label = "Value",
                    value = value,
                    onValueChange = {
                        value = it
                        errorText = null
                    },
                    secret = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                )
                errorText?.let { Text(text = it, color = colors.bad, fontSize = YankType.meta) }
            }
        },
        confirmButton = {
            TextButton(
                enabled = name.isNotBlank(),
                onClick = {
                    val failure = runCatching {
                        if (index == null) {
                            syncEngine.addRequestHeader(address, name, value)
                        } else {
                            syncEngine.replaceRequestHeader(address, index, name, value)
                        }
                    }.exceptionOrNull()
                    if (failure == null) {
                        onSaved()
                    } else {
                        errorText = failure.message ?: "Could not save that header."
                    }
                },
            ) {
                Text("Save")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

/** Shows the one-time recovery key of a new account until the user confirms they saved it. */
@Composable
internal fun RecoveryKeyGate(
    syncState: SyncUiState,
    syncEngine: SyncEngine,
    repository: ClipRepository,
) {
    val recoveryKey = syncState.pendingRecoveryKey ?: return
    val context = LocalContext.current
    val view = LocalView.current
    RecoveryKeyDialog(
        recoveryKey = recoveryKey,
        keyChanged = syncState.recoveryKeyChanged,
        onCopy = {
            val payload = if (syncState.serverAddress.isNotBlank()) {
                "$RECOVERY_PASTE_PREFIX${syncState.serverAddress}\n$recoveryKey"
            } else {
                recoveryKey
            }
            val copied = ClipboardCapture.copyPlainText(context, repository, payload, sensitive = true)
            performYankHaptic(view, if (copied) YankHaptic.CONFIRM else YankHaptic.REJECT)
            copied
        },
        onConfirmed = {
            syncEngine.confirmRecoveryKeySaved()
            performYankHaptic(view, YankHaptic.CONFIRM)
        },
    )
}

@Composable
private fun RecoveryKeyDialog(
    recoveryKey: String,
    keyChanged: Boolean,
    onCopy: () -> Boolean,
    onConfirmed: () -> Unit,
) {
    val colors = LocalYankColors.current
    val reduceMotion = LocalReduceMotion.current
    var holdProgress by remember { mutableFloatStateOf(0f) }
    var holding by remember { mutableStateOf(false) }
    var confirmed by remember { mutableStateOf(false) }
    var copied by remember { mutableStateOf(false) }
    var copyNonce by remember { mutableIntStateOf(0) }
    var copyFailed by remember { mutableStateOf(false) }

    fun confirmOnce() {
        if (confirmed) return
        confirmed = true
        holding = false
        onConfirmed()
    }

    LaunchedEffect(copyNonce) {
        if (copyNonce > 0) {
            copied = true
            delay(COPY_FEEDBACK_MS)
            copied = false
        }
    }

    LaunchedEffect(holding, reduceMotion) {
        if (!holding) {
            holdProgress = 0f
            return@LaunchedEffect
        }
        val startMs = SystemClock.elapsedRealtime()
        if (reduceMotion) {
            delay(HOLD_CONFIRM_DURATION_MS)
            confirmOnce()
        } else {
            while (isActive) {
                delay(HOLD_TICK_MS)
                val elapsed = SystemClock.elapsedRealtime() - startMs
                holdProgress = (elapsed.toFloat() / HOLD_CONFIRM_DURATION_MS.toFloat()).coerceIn(0f, 1f)
                if (elapsed >= HOLD_CONFIRM_DURATION_MS) {
                    confirmOnce()
                    break
                }
            }
        }
    }

    AlertDialog(
        onDismissRequest = {},
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text(if (keyChanged) "Your recovery key changed. Save the new one." else "Save your recovery key") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
            ) {
                Text(
                    text = "It is the only way back if you lose every device. Yank shows it once.",
                    fontSize = YankType.body,
                    color = colors.text2,
                )
                val formattedKey = remember(recoveryKey) {
                    recoveryKey.split("-").chunked(KEY_GROUP_SIZE).joinToString("\n") { it.joinToString("-") }
                }
                Text(
                    text = formattedKey,
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = YankType.code,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(YankRadius.group))
                        .background(colors.group)
                        .padding(YankSpace.s4),
                )
                TextButton(
                    onClick = {
                        if (onCopy()) {
                            copyFailed = false
                            copyNonce += 1
                        } else {
                            copyFailed = true
                        }
                    },
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = YankControlTarget.touch),
                ) {
                    Text(text = if (copied) "Copied" else "Copy", color = colors.accentText)
                }
                Text(
                    text = if (copyFailed) "Could not copy the recovery key." else "Copying keeps it out of your history.",
                    fontSize = YankType.meta,
                    color = if (copyFailed) colors.bad else colors.text2,
                )
            }
        },
        confirmButton = {
            val holdFilled = if (reduceMotion) holding else holdProgress > HOLD_TEXT_SWITCH_PROGRESS
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(IntrinsicSize.Min)
                    .heightIn(min = YankControlTarget.touch)
                    .clip(RoundedCornerShape(YankRadius.row))
                    .background(if (reduceMotion && holding) colors.accent else colors.field)
                    .semantics(mergeDescendants = true) {
                        role = Role.Button
                        contentDescription = "Hold: I saved it"
                        onClick(label = "Confirm saved") {
                            confirmOnce()
                            true
                        }
                        customActions = listOf(
                            CustomAccessibilityAction(label = "Confirm saved") {
                                confirmOnce()
                                true
                            },
                        )
                    }
                    .pointerInput(Unit) {
                        detectTapGestures(
                            onPress = {
                                holding = true
                                tryAwaitRelease()
                                holding = false
                            },
                        )
                    },
                contentAlignment = Alignment.Center,
            ) {
                if (!reduceMotion) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth(holdProgress)
                            .fillMaxHeight()
                            .align(Alignment.CenterStart)
                            .background(colors.accent),
                    )
                }
                Text(
                    text = "Hold: I saved it",
                    fontSize = YankType.body,
                    fontWeight = FontWeight.SemiBold,
                    color = if (holdFilled) colors.accentInk else MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s3),
                )
            }
        },
    )
}

/** Splits a pasted "Yank recovery key for <server>" note into the server and the key. */
internal fun extractPastedRecoveryNote(raw: String): Pair<String, String>? {
    val lines = raw.lineSequence()
        .map { it.trim() }
        .filter { it.isNotEmpty() }
        .toList()
    if (lines.size < 2 || !lines[0].startsWith(RECOVERY_PASTE_PREFIX)) return null
    val address = lines[0].removePrefix(RECOVERY_PASTE_PREFIX).trim()
    val key = lines.drop(1).joinToString(" ").trim()
    if (address.isEmpty() || key.isEmpty()) return null
    return address to key
}

internal fun formatCountdown(seconds: Long): String {
    val clamped = seconds.coerceAtLeast(0L)
    return String.format(Locale.US, "%d:%02d", clamped / 60L, clamped % 60L)
}

/** How a device row ends: "This phone", "Up to date", "Can’t reach it since 4 Dec", or its platform when the server has not seen it. */
internal fun formatDeviceStatus(device: SyncDeviceEntry, nowSeconds: Long): String = when {
    device.isCurrentDevice -> "This phone"
    device.lastSeenAtSeconds <= 0L -> formatPlatformLabel(device.platform)
    nowSeconds - device.lastSeenAtSeconds <= DEVICE_REACHABLE_SECONDS -> "Up to date"
    else -> "Can’t reach it since " + formatShortDate(device.lastSeenAtSeconds)
}

/** A day and month such as "4 Dec", from seconds since 1970. */
internal fun formatShortDate(seconds: Long): String =
    SimpleDateFormat("d MMM", Locale.getDefault()).format(Date(seconds * MILLIS_PER_SECOND))

private const val DEVICE_REACHABLE_SECONDS = 24L * 60L * 60L
private const val MILLIS_PER_SECOND = 1000L

internal fun formatPlatformLabel(raw: String): String = when (raw) {
    "macOS" -> "Mac"
    "iOS" -> "iPhone"
    "windows" -> "Windows"
    "android" -> "Android"
    "linux" -> "Linux"
    "web" -> "Browser"
    else -> raw.ifBlank { "Device" }
}
