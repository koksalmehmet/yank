// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import android.util.Log
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.InboxTokenInfo
import com.thepatientzero.yank.sync.SyncDeviceEntry
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSegmented
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch

private const val DEVICES_TAG = "YankDevices"
private const val TOAST_DURATION_MS = 1500L
private const val MILLIS_PER_SECOND = 1000L
private const val COPY_FEEDBACK_MS = 2000L
private val TOP_BAR_HEIGHT = 52.dp
private val TOP_BAR_SIDE = 72.dp
private val TOAST_BOTTOM = 48.dp
private val SEND_KEY_MAX_HEIGHT = 160.dp
private val TOKEN_KINDS = listOf("webhook" to "Webhook", "agent" to "Agent")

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
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var webAddress by remember(syncState.webClientAddress) { mutableStateOf(syncState.webClientAddress) }
    var webAddressError by remember { mutableStateOf<String?>(null) }
    var showWebAddress by remember { mutableStateOf(false) }
    var showHeaders by remember { mutableStateOf(false) }
    var showRemoveThisPhone by remember { mutableStateOf(false) }
    var deviceToRemove by remember { mutableStateOf<SyncDeviceEntry?>(null) }
    var showNewRecoveryKey by remember { mutableStateOf(false) }

    var inboxTokens by remember { mutableStateOf<List<InboxTokenInfo>>(emptyList()) }
    var inboxError by remember { mutableStateOf<String?>(null) }
    var showNewToken by remember { mutableStateOf(false) }
    var creatingToken by remember { mutableStateOf(false) }
    var createdTokenValue by remember { mutableStateOf<String?>(null) }
    var tokenToRevoke by remember { mutableStateOf<InboxTokenInfo?>(null) }

    var toastVisible by remember { mutableStateOf(false) }
    var toastLabel by remember { mutableStateOf("") }
    var toastIsError by remember { mutableStateOf(false) }
    var toastNonce by remember { mutableIntStateOf(0) }

    fun showToast(label: String, isError: Boolean = false) {
        toastLabel = label
        toastIsError = isError
        toastNonce += 1
    }

    LaunchedEffect(toastNonce) {
        if (toastNonce > 0) {
            toastVisible = true
            delay(TOAST_DURATION_MS)
            toastVisible = false
        }
    }

    suspend fun refreshInboxTokens() {
        try {
            inboxTokens = syncEngine.listInboxTokens()
            inboxError = null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(DEVICES_TAG, "Failed to load inbox tokens: ${error.message}", error)
            inboxError = error.message ?: "Could not load send keys"
        }
    }

    LaunchedEffect(syncState.connected) {
        if (syncState.connected) {
            syncEngine.refreshDevices()
            refreshInboxTokens()
        }
    }

    val unimportedLocalClips by remember(syncState.connected, syncState.accountIdHex) {
        if (syncState.connected && syncState.accountIdHex.isNotEmpty()) {
            repository.observeLiveClipCountOutsideAccount(syncState.accountIdHex)
        } else {
            flowOf(0)
        }
    }.collectAsState(initial = 0)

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
                        syncState.devices.forEachIndexed { index, device ->
                            GroupRow(
                                title = device.name,
                                value = formatDeviceStatus(device, System.currentTimeMillis() / MILLIS_PER_SECOND),
                                divider = index < syncState.devices.lastIndex,
                                onClick = if (device.canRemove) ({ deviceToRemove = device }) else null,
                            )
                        }
                    } else {
                        GroupRow(title = repository.deviceName, value = "This phone", divider = false)
                    }
                }

                val recovery = syncState.recovery
                if (syncState.connected && recovery != null) {
                    Spacer(modifier = Modifier.height(YankSpace.s3))
                    GroupCard {
                        GroupRow(
                            title = "Recovery key",
                            value = if (recovery.savedAtSeconds > 0L) "Saved " + formatShortDate(recovery.savedAtSeconds) else null,
                        )
                        GroupRow(
                            title = if (recovery.separate) "Make a new one…" else "Set up a separate one…",
                            divider = false,
                            onClick = { showNewRecoveryKey = true },
                        )
                    }
                }

                if (syncState.connected) {
                    ConnectedGroups(
                        syncState = syncState,
                        unimportedLocalClips = unimportedLocalClips,
                        inboxTokens = inboxTokens,
                        inboxError = inboxError,
                        onSyncNow = {
                            scope.launch {
                                syncEngine.syncNow()
                                refreshInboxTokens()
                            }
                        },
                        onEditWebAddress = { showWebAddress = true },
                        onOpenHeaders = { showHeaders = true },
                        onImportLocalClips = {
                            scope.launch {
                                try {
                                    syncEngine.importLocalClipsToCurrentAccount()
                                    performYankHaptic(view, YankHaptic.CONFIRM)
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (error: Exception) {
                                    Log.w(DEVICES_TAG, "Failed to import local clips: ${error.message}", error)
                                    showToast(error.message ?: "Could not import clips", isError = true)
                                }
                            }
                        },
                        onCreateToken = { showNewToken = true },
                        onRevokeToken = { tokenToRevoke = it },
                        onRemoveThisPhone = { showRemoveThisPhone = true },
                    )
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

    if (showWebAddress) {
        AlertDialog(
            onDismissRequest = { showWebAddress = false },
            title = { Text("Web address") },
            text = {
                YankField(
                    label = "Address of your Yank web client",
                    value = webAddress,
                    onValueChange = {
                        webAddress = it
                        webAddressError = null
                    },
                    placeholder = "https://yank.example.com",
                    isError = webAddressError != null,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val failure = syncEngine.updateWebClientAddress(webAddress)
                        webAddressError = failure
                        if (failure == null) {
                            showWebAddress = false
                            performYankHaptic(view, YankHaptic.CONFIRM)
                            showToast("Saved")
                        }
                    },
                ) {
                    Text("Save")
                }
            },
            dismissButton = {
                TextButton(onClick = { showWebAddress = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showHeaders) {
        RequestHeadersDialog(
            address = syncState.serverAddress,
            syncEngine = syncEngine,
            onDismiss = { showHeaders = false },
        )
    }

    deviceToRemove?.let { device ->
        AlertDialog(
            onDismissRequest = { deviceToRemove = null },
            title = { Text("Remove ${device.name}?") },
            text = {
                val pairAgain = syncState.devices.filter { it.needsPairAgain && it.idHex != device.idHex }
                val lines = listOfNotNull(
                    "It stops syncing. Yank changes the account key, and your other devices keep working.",
                    pairAgain.takeIf { it.isNotEmpty() }?.let { "${it.joinToString { entry -> entry.name }} will need to pair again." },
                    "Yank also makes your recovery key. Save it when it appears.".takeIf { syncState.recovery?.separate == false },
                )
                Text(lines.joinToString("\n\n"))
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        deviceToRemove = null
                        scope.launch {
                            try {
                                val pairAgain = syncEngine.removeDevice(device.idHex)
                                performYankHaptic(view, YankHaptic.CONFIRM)
                                showToast(
                                    if (pairAgain.isEmpty()) {
                                        "${device.name} removed"
                                    } else {
                                        "${device.name} removed. Pair ${pairAgain.joinToString()} again."
                                    },
                                )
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

    if (showRemoveThisPhone) {
        AlertDialog(
            onDismissRequest = { showRemoveThisPhone = false },
            title = { Text("Remove this phone?") },
            text = {
                Text(
                    "It stops syncing with ${syncState.serverAddress}. Your other devices keep working. " +
                        "Clips already on this phone stay here; Saved items from other devices are removed.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showRemoveThisPhone = false
                        scope.launch {
                            try {
                                syncEngine.disconnect()
                                showToast("This phone removed")
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(DEVICES_TAG, "Failed to remove this phone: ${error.message}", error)
                                showToast(error.message ?: "Could not remove this phone", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Remove", color = colors.bad)
                }
            },
            dismissButton = {
                TextButton(onClick = { showRemoveThisPhone = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showNewToken) {
        var tokenName by remember { mutableStateOf("") }
        var tokenKindIndex by remember { mutableIntStateOf(0) }
        AlertDialog(
            onDismissRequest = { if (!creatingToken) showNewToken = false },
            title = { Text("New send key") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s4)) {
                    YankField(label = "Name", value = tokenName, onValueChange = { tokenName = it }, enabled = !creatingToken)
                    YankSegmented(
                        options = TOKEN_KINDS.map { it.second },
                        selectedIndex = tokenKindIndex,
                        onSelect = { if (!creatingToken) tokenKindIndex = it },
                    )
                }
            },
            confirmButton = {
                TextButton(
                    enabled = tokenName.isNotBlank() && !creatingToken,
                    onClick = {
                        creatingToken = true
                        scope.launch {
                            try {
                                val created = syncEngine.createInboxToken(tokenName.trim(), TOKEN_KINDS[tokenKindIndex].first)
                                showNewToken = false
                                createdTokenValue = created.token
                                refreshInboxTokens()
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                showNewToken = false
                                Log.w(DEVICES_TAG, "Failed to create send key: ${error.message}", error)
                                inboxError = error.message ?: "Could not create the send key"
                            } finally {
                                creatingToken = false
                            }
                        }
                    },
                ) {
                    Text(if (creatingToken) "Creating…" else "Create")
                }
            },
            dismissButton = {
                TextButton(enabled = !creatingToken, onClick = { showNewToken = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    val tokenToDisplay = createdTokenValue
    if (tokenToDisplay != null) {
        var sendKeyCopied by remember(tokenToDisplay) { mutableStateOf(false) }
        var sendKeyCopyNonce by remember(tokenToDisplay) { mutableIntStateOf(0) }
        var sendKeyCopyError by remember(tokenToDisplay) { mutableStateOf<String?>(null) }

        LaunchedEffect(sendKeyCopyNonce) {
            if (sendKeyCopyNonce > 0) {
                sendKeyCopied = true
                delay(COPY_FEEDBACK_MS)
                sendKeyCopied = false
            }
        }

        AlertDialog(
            onDismissRequest = {},
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            title = { Text("Send key") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s3)) {
                    Text(
                        text = "Shown once. Copy it and keep it safe.",
                        fontSize = YankType.body,
                        color = colors.text2,
                    )
                    Text(
                        text = tokenToDisplay,
                        fontFamily = FontFamily.Monospace,
                        fontSize = YankType.code,
                        modifier = Modifier
                            .heightIn(max = SEND_KEY_MAX_HEIGHT)
                            .verticalScroll(rememberScrollState()),
                    )
                    sendKeyCopyError?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        if (ClipboardCapture.copyPlainText(context, repository, tokenToDisplay, sensitive = true)) {
                            sendKeyCopyError = null
                            sendKeyCopyNonce += 1
                            performYankHaptic(view, YankHaptic.CONFIRM)
                        } else {
                            sendKeyCopyError = "Could not copy the send key."
                            performYankHaptic(view, YankHaptic.REJECT)
                        }
                    },
                ) {
                    Text(if (sendKeyCopied) "Copied" else "Copy")
                }
            },
            dismissButton = {
                TextButton(onClick = { createdTokenValue = null }) {
                    Text("Done")
                }
            },
        )
    }

    val pendingRevoke = tokenToRevoke
    if (pendingRevoke != null) {
        AlertDialog(
            onDismissRequest = { tokenToRevoke = null },
            title = { Text("Remove ${pendingRevoke.name}?") },
            text = { Text("${pendingRevoke.name} can no longer send clips to Yank.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        val targetId = pendingRevoke.id
                        tokenToRevoke = null
                        scope.launch {
                            try {
                                syncEngine.deleteInboxToken(targetId)
                                refreshInboxTokens()
                                performYankHaptic(view, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(DEVICES_TAG, "Failed to remove send key: ${error.message}", error)
                                inboxError = error.message ?: "Could not remove the send key"
                            }
                        }
                    },
                ) {
                    Text("Remove", color = colors.bad)
                }
            },
            dismissButton = {
                TextButton(onClick = { tokenToRevoke = null }) {
                    Text("Cancel")
                }
            },
        )
    }
}

@Composable
private fun ConnectedGroups(
    syncState: SyncUiState,
    unimportedLocalClips: Int,
    inboxTokens: List<InboxTokenInfo>,
    inboxError: String?,
    onSyncNow: () -> Unit,
    onEditWebAddress: () -> Unit,
    onOpenHeaders: () -> Unit,
    onImportLocalClips: () -> Unit,
    onCreateToken: () -> Unit,
    onRevokeToken: (InboxTokenInfo) -> Unit,
    onRemoveThisPhone: () -> Unit,
) {
    val colors = LocalYankColors.current
    GroupTitle("Server")
    GroupCard {
        GroupRow(title = "Server", value = syncState.serverAddress)
        GroupRow(
            title = "Sync now",
            value = if (syncState.isSyncing) "Syncing…" else syncState.statusText,
            onClick = if (syncState.isSyncing) null else onSyncNow,
        )
        GroupRow(
            title = "Web address",
            value = syncState.webClientAddress.ifBlank { "Not set" },
            showChevron = true,
            onClick = onEditWebAddress,
        )
        GroupRow(
            title = "Request headers",
            showChevron = true,
            divider = false,
            onClick = onOpenHeaders,
        )
    }
    syncState.errorMessage?.let { message ->
        Text(
            text = message,
            fontSize = YankType.meta,
            color = colors.bad,
            modifier = Modifier.padding(horizontal = YankSpace.s5, vertical = YankSpace.s2),
        )
    }

    if (unimportedLocalClips > 0) {
        Spacer(modifier = Modifier.height(YankSpace.s3))
        GroupCard {
            GroupRow(
                title = if (unimportedLocalClips == 1) {
                    "Import 1 clip from this phone"
                } else {
                    "Import $unimportedLocalClips clips from this phone"
                },
                divider = false,
                onClick = onImportLocalClips,
            )
        }
    }

    GroupTitle("Send to Yank")
    GroupCard {
        inboxTokens.forEach { token ->
            GroupRow(
                title = token.name,
                value = token.kind,
                trailing = {
                    IconButton(onClick = { onRevokeToken(token) }) {
                        Icon(Icons.Outlined.Delete, contentDescription = "Remove ${token.name}", tint = colors.bad)
                    }
                },
            )
        }
        GroupRow(title = "Create send key", titleColor = colors.accentText, divider = false, onClick = onCreateToken)
    }
    inboxError?.let { message ->
        Text(
            text = message,
            fontSize = YankType.meta,
            color = colors.bad,
            modifier = Modifier.padding(horizontal = YankSpace.s5, vertical = YankSpace.s2),
        )
    }

    Spacer(modifier = Modifier.height(YankSpace.s5))
    GroupCard {
        GroupRow(title = "Remove this phone", titleColor = colors.bad, divider = false, onClick = onRemoveThisPhone)
    }
}
