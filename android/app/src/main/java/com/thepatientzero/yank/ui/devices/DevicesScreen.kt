// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import android.icu.text.ListFormatter
import android.util.Log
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
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.SyncDeviceEntry
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val DEVICES_TAG = "YankDevices"
private const val TOAST_DURATION_MS = 1500L
private const val NOTICE_DURATION_MS = 4000L
private const val MILLIS_PER_SECOND = 1000L
private val TOP_BAR_HEIGHT = 52.dp
private val TOP_BAR_SIDE = 72.dp
private val TOAST_BOTTOM = 48.dp

@Composable
fun DevicesScreen(
    syncState: SyncUiState,
    syncEngine: SyncEngine,
    repository: ClipRepository,
    onBack: () -> Unit,
    onAddDevice: () -> Unit,
    onUseRecoveryKey: () -> Unit,
    onConnectServer: () -> Unit,
) {
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var showTurnOffSync by remember { mutableStateOf(false) }
    var deviceToRemove by remember { mutableStateOf<SyncDeviceEntry?>(null) }
    var showNewRecoveryKey by remember { mutableStateOf(false) }
    var inboxProblem by remember { mutableStateOf<String?>(null) }

    var toastVisible by remember { mutableStateOf(false) }
    var toastLabel by remember { mutableStateOf("") }
    var toastIsError by remember { mutableStateOf(false) }
    var toastDurationMs by remember { mutableLongStateOf(TOAST_DURATION_MS) }
    var toastNonce by remember { mutableIntStateOf(0) }

    fun showToast(label: String, isError: Boolean = false, durationMs: Long = TOAST_DURATION_MS) {
        toastLabel = label
        toastIsError = isError
        toastDurationMs = durationMs
        toastNonce += 1
    }

    LaunchedEffect(toastNonce) {
        if (toastNonce > 0) {
            toastVisible = true
            delay(toastDurationMs)
            toastVisible = false
        }
    }

    LaunchedEffect(syncState.connected) {
        if (syncState.connected) syncEngine.refreshDevices()
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.group),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(TOP_BAR_HEIGHT)
                    .padding(horizontal = YankSpace.s2),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back")
                    }
                }
                Text(
                    text = "Devices",
                    fontSize = YankType.body,
                    fontWeight = FontWeight.SemiBold,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = onAddDevice) {
                    Text(
                        text = "Add device",
                        fontSize = YankType.body,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.accentText,
                    )
                }
            }

            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .navigationBarsPadding(),
            ) {
                Spacer(modifier = Modifier.height(YankSpace.s2))
                GroupCard {
                    if (syncState.connected && syncState.devices.isNotEmpty()) {
                        val nowSeconds = System.currentTimeMillis() / MILLIS_PER_SECOND
                        syncState.devices.forEachIndexed { index, device ->
                            val status = formatDeviceStatus(device, nowSeconds)
                            GroupRow(
                                title = device.name,
                                subtitle = status,
                                subtitleIsProblem = status.startsWith(CANT_REACH_PREFIX),
                                value = if (device.isCurrentDevice) THIS_PHONE else null,
                                divider = index < syncState.devices.lastIndex,
                                trailing = if (device.canRemove) {
                                    ({ DeviceMenu(device = device, onRemove = { deviceToRemove = device }) })
                                } else {
                                    null
                                },
                            )
                        }
                    } else {
                        GroupRow(
                            title = repository.deviceName,
                            subtitle = "Clips stay on this phone",
                            value = THIS_PHONE,
                            divider = false,
                        )
                    }
                }

                val recovery = syncState.recovery
                if (syncState.connected && recovery != null) {
                    Spacer(modifier = Modifier.height(YankSpace.s3))
                    GroupCard {
                        GroupRow(
                            title = "Recovery key",
                            value = when {
                                syncState.pendingRecoveryKey != null -> "Not saved yet"
                                recovery.savedAtSeconds > 0L -> "Saved " + formatShortDate(recovery.savedAtSeconds)
                                else -> "Saved"
                            },
                        )
                        GroupRow(
                            title = "Make a new one…",
                            divider = false,
                            onClick = { showNewRecoveryKey = true },
                        )
                    }
                }

                if (syncState.connected) {
                    Spacer(modifier = Modifier.height(YankSpace.s3))
                    GroupCard {
                        InboxSwitchRow(
                            syncEngine = syncEngine,
                            repository = repository,
                            serverAddress = syncState.serverAddress,
                            onProblem = { inboxProblem = it },
                        )
                    }
                    inboxProblem?.let { message ->
                        Text(
                            text = message,
                            fontSize = YankType.meta,
                            color = colors.bad,
                            modifier = Modifier.padding(horizontal = YankSpace.s5, vertical = YankSpace.s2),
                        )
                    }

                    Spacer(modifier = Modifier.height(YankSpace.s3))
                    GroupCard {
                        GroupRow(title = "Server", value = syncState.serverAddress, divider = false)
                    }
                    syncState.errorMessage?.let { message ->
                        Text(
                            text = message,
                            fontSize = YankType.meta,
                            color = colors.bad,
                            modifier = Modifier.padding(horizontal = YankSpace.s5, vertical = YankSpace.s2),
                        )
                    }

                    if (syncState.accountRemoved) {
                        Spacer(modifier = Modifier.height(YankSpace.s5))
                        GroupCard {
                            GroupRow(
                                title = "Turn off sync",
                                titleColor = colors.bad,
                                divider = false,
                                onClick = { showTurnOffSync = true },
                            )
                        }
                    }
                } else {
                    Spacer(modifier = Modifier.height(YankSpace.s3))
                    GroupCard {
                        GroupRow(title = "Use recovery key", showChevron = true, onClick = onUseRecoveryKey)
                        GroupRow(
                            title = "Connect to your Yank server",
                            showChevron = true,
                            divider = false,
                            onClick = onConnectServer,
                        )
                    }
                }
                Spacer(modifier = Modifier.height(YankSpace.s6))
            }
        }

        YankToast(
            visible = toastVisible,
            label = toastLabel,
            nonce = toastNonce,
            isError = toastIsError,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(bottom = TOAST_BOTTOM),
        )
    }

    deviceToRemove?.let { device ->
        val pairAgain = syncState.devices.filter { it.needsPairAgain && it.idHex != device.idHex }.map { it.name }
        AlertDialog(
            onDismissRequest = { deviceToRemove = null },
            title = { Text("Remove ${device.name}?") },
            text = {
                val lines = listOfNotNull(
                    "It stops syncing. Your other devices keep working.",
                    "Yank also makes your recovery key. Save it when it appears.".takeIf { syncState.recovery?.separate == false },
                    pairAgain.takeIf { it.isNotEmpty() }?.let { "${joinNames(it)} will need to pair again." },
                )
                Text(lines.joinToString(" "))
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        deviceToRemove = null
                        scope.launch {
                            try {
                                val mustPairAgain = syncEngine.removeDevice(device.idHex)
                                performYankHaptic(view, YankHaptic.CONFIRM)
                                if (mustPairAgain.isEmpty()) {
                                    showToast("${device.name} removed.")
                                } else {
                                    showToast(
                                        "${device.name} removed. ${joinNames(mustPairAgain)} will need to pair again.",
                                        durationMs = NOTICE_DURATION_MS,
                                    )
                                }
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(DEVICES_TAG, "Failed to remove ${device.name}: ${error.message}", error)
                                performYankHaptic(view, YankHaptic.REJECT)
                                showToast(error.message ?: "Could not remove ${device.name}", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Remove", color = colors.bad)
                }
            },
            dismissButton = {
                TextButton(onClick = { deviceToRemove = null }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showNewRecoveryKey) {
        val firstSeparateKey = syncState.recovery?.separate == false
        AlertDialog(
            onDismissRequest = { showNewRecoveryKey = false },
            title = { Text(if (firstSeparateKey) "Set up a separate recovery key?" else "Make a new recovery key?") },
            text = {
                Text(if (firstSeparateKey) "Your devices keep working. Yank shows the new key once." else "The old one stops working.")
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showNewRecoveryKey = false
                        scope.launch {
                            try {
                                syncEngine.makeNewRecoveryKey()
                                performYankHaptic(view, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(DEVICES_TAG, "Failed to make a new recovery key: ${error.message}", error)
                                performYankHaptic(view, YankHaptic.REJECT)
                                showToast(error.message ?: "Could not make a new recovery key", isError = true)
                            }
                        }
                    },
                ) {
                    Text(if (firstSeparateKey) "Set up" else "Make new key")
                }
            },
            dismissButton = {
                TextButton(onClick = { showNewRecoveryKey = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showTurnOffSync) {
        AlertDialog(
            onDismissRequest = { showTurnOffSync = false },
            title = { Text("Turn off sync?") },
            text = {
                Text(
                    "It stops syncing with ${syncState.serverAddress}. Your other devices keep working. " +
                        "Your clips and Saved items stay on this phone.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showTurnOffSync = false
                        scope.launch {
                            try {
                                syncEngine.disconnect()
                                showToast("Sync turned off")
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(DEVICES_TAG, "Failed to turn off sync: ${error.message}", error)
                                showToast(error.message ?: "Could not turn off sync", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Turn off sync", color = colors.bad)
                }
            },
            dismissButton = {
                TextButton(onClick = { showTurnOffSync = false }) {
                    Text("Cancel")
                }
            },
        )
    }
}

/** The more button of a device row; it holds Remove. */
@Composable
private fun DeviceMenu(device: SyncDeviceEntry, onRemove: () -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) {
            Icon(Icons.Outlined.MoreVert, contentDescription = "More for ${device.name}")
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            DropdownMenuItem(
                text = { Text("Remove") },
                onClick = {
                    open = false
                    onRemove()
                },
            )
        }
    }
}

/** Names as the person's language joins them: "A and B". */
private fun joinNames(names: List<String>): String = ListFormatter.getInstance().format(names)

private const val THIS_PHONE = "This phone"
