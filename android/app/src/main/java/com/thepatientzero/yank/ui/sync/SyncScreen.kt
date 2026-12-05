// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.sync

import android.util.Log
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.gestures.detectTapGestures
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
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.password
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.InboxTokenInfo
import com.thepatientzero.yank.sync.PairingApprovalResult
import com.thepatientzero.yank.sync.PairingExpiredException
import com.thepatientzero.yank.sync.PairingOffer
import com.thepatientzero.yank.sync.PairingRequestState
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncRequestHeaders
import com.thepatientzero.yank.sync.SyncUiState
import kotlinx.coroutines.flow.flowOf
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.net.SocketTimeoutException

private const val SYNC_SCREEN_TAG = "YankSyncScreen"

private enum class JoinMode(val label: String) {
    PAIR("Code"),
    NEW("New"),
    RECOVER("Recovery"),
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SyncScreen(
    syncState: SyncUiState,
    syncEngine: SyncEngine,
    repository: ClipRepository,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var mode by remember { mutableStateOf(JoinMode.PAIR) }
    var serverAddress by remember { mutableStateOf(syncState.serverAddress) }
    var webClientAddress by remember(syncState.webClientAddress) { mutableStateOf(syncState.webClientAddress) }
    var webClientError by remember { mutableStateOf<String?>(null) }
    var enrolToken by remember { mutableStateOf("") }
    var pairingCode by remember { mutableStateOf("") }
    var recoveryKeyInput by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    var showScanner by remember { mutableStateOf(false) }
    var pendingRequest by remember { mutableStateOf<PairingRequestState?>(null) }
    var activeOffer by remember { mutableStateOf<PairingOffer?>(null) }
    var offerConfirmationInput by remember { mutableStateOf("") }
    var offerStatus by remember { mutableStateOf<String?>(null) }
    var offerWaitingForDevice by remember { mutableStateOf(false) }
    var offerExpired by remember { mutableStateOf(false) }
    var showRecoverySheet by remember { mutableStateOf(false) }
    var showDisconnectConfirm by remember { mutableStateOf(false) }
    val headerAddress = if (syncState.connected) syncState.serverAddress else serverAddress
    var headerNames by remember { mutableStateOf(syncEngine.requestHeaderNames(headerAddress)) }
    var headerDialog by remember { mutableStateOf<HeaderDialog?>(null) }

    val unimportedLocalClips by remember(syncState.connected, syncState.accountIdHex) {
        if (syncState.connected && syncState.accountIdHex.isNotEmpty()) {
            repository.observeLiveClipCountOutsideAccount(syncState.accountIdHex)
        } else {
            flowOf(0)
        }
    }.collectAsState(initial = 0)

    var inboxTokens by remember { mutableStateOf<List<InboxTokenInfo>>(emptyList()) }
    var inboxError by remember { mutableStateOf<String?>(null) }
    var showNewTokenDialog by remember { mutableStateOf(false) }
    var createdTokenValue by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(headerAddress) {
        headerNames = syncEngine.requestHeaderNames(headerAddress)
    }

    LaunchedEffect(syncState.connected) {
        headerDialog = null
        headerNames = syncEngine.requestHeaderNames(headerAddress)
        if (syncState.connected) {
            syncEngine.loadPersistedDevices()
            try {
                inboxTokens = syncEngine.listInboxTokens()
                inboxError = null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(SYNC_SCREEN_TAG, "Failed to load inbox tokens: ${error.message}", error)
                inboxError = error.message ?: "Could not load inbox tokens"
            }
        }
    }

    LaunchedEffect(pendingRequest) {
        val req = pendingRequest ?: return@LaunchedEffect
        while (isActive) {
            if (System.currentTimeMillis() / 1000L >= req.expiresAt) {
                errorText = "Pairing code expired. Ask for a new code."
                pendingRequest = null
                break
            }
            delay(1500L)
            if (System.currentTimeMillis() / 1000L >= req.expiresAt) {
                errorText = "Pairing code expired. Ask for a new code."
                pendingRequest = null
                break
            }
            try {
                val joined = syncEngine.pollPairingJoin(req)
                if (joined) {
                    pendingRequest = null
                    errorText = null
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                    break
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (expired: PairingExpiredException) {
                errorText = expired.message ?: "Pairing code expired. Ask for a new code."
                pendingRequest = null
                break
            } catch (timeout: SocketTimeoutException) {
                Log.w(SYNC_SCREEN_TAG, "Pairing poll timed out, retrying: ${timeout.message}")
            } catch (error: Exception) {
                Log.w(SYNC_SCREEN_TAG, "Pairing failed: ${error.message}", error)
                errorText = error.message ?: "Pairing failed"
                pendingRequest = null
                break
            }
        }
    }

    LaunchedEffect(activeOffer, offerWaitingForDevice) {
        val offer = activeOffer ?: return@LaunchedEffect
        while (isActive) {
            val nowSec = System.currentTimeMillis() / 1000L
            if (nowSec >= offer.expiresAt) {
                offerExpired = true
                offerWaitingForDevice = false
                offerStatus = "Pairing code expired. Close and try again."
                syncEngine.cancelPairingOffer()
                break
            }
            delay(1500L)
            if (!offerWaitingForDevice) continue
            try {
                when (syncEngine.pollPairingOfferCompletion(offer)) {
                    is PairingApprovalResult.Paired -> {
                        performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        offerWaitingForDevice = false
                        activeOffer = null
                        break
                    }
                    PairingApprovalResult.WaitingForDevice -> Unit
                    PairingApprovalResult.NoMatchingRequest -> Unit
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (expired: PairingExpiredException) {
                offerExpired = true
                offerWaitingForDevice = false
                offerStatus = expired.message ?: "Pairing code expired. Close and try again."
                break
            } catch (timeout: SocketTimeoutException) {
                Log.w(SYNC_SCREEN_TAG, "Outgoing pairing poll timed out, retrying: ${timeout.message}")
            } catch (error: Exception) {
                Log.w(SYNC_SCREEN_TAG, "Outgoing pairing poll failed: ${error.message}", error)
                offerStatus = error.message ?: "Could not verify pairing yet. Retrying…"
            }
        }
    }

    if (showScanner) {
        QrScannerScreen(
            onScanned = { scanned ->
                showScanner = false
                serverAddress = scanned.serverAddress
                pairingCode = scanned.pairingCode
                mode = JoinMode.PAIR
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
            },
            onClose = { showScanner = false },
        )
        return
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.surface,
        topBar = {
            TopAppBar(
                title = { Text("Sync") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back")
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.surface,
                ),
            )
        },
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .navigationBarsPadding(),
        ) {
            if (!syncState.connected) {
                item {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(YankSpace.xl),
                        verticalArrangement = Arrangement.spacedBy(YankSpace.lg),
                    ) {
                        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                            JoinMode.entries.forEachIndexed { index, item ->
                                SegmentedButton(
                                    selected = mode == item,
                                    onClick = {
                                        mode = item
                                        errorText = null
                                    },
                                    shape = SegmentedButtonDefaults.itemShape(index, JoinMode.entries.size),
                                ) {
                                    Text(item.label)
                                }
                            }
                        }

                        OutlinedTextField(
                            value = serverAddress,
                            onValueChange = { serverAddress = it },
                            label = { Text("Server address") },
                            placeholder = { Text("https://sync.example.com") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                        )

                        RequestHeadersSection(
                            names = headerNames,
                            address = headerAddress,
                            syncEngine = syncEngine,
                            horizontalPadding = 0.dp,
                            onChanged = { headerNames = it },
                            onOpenDialog = { headerDialog = HeaderDialog(it) },
                        )

                        when (mode) {
                            JoinMode.PAIR -> {
                                OutlinedTextField(
                                    value = pairingCode,
                                    onValueChange = { pairingCode = it },
                                    label = { Text("Pairing code") },
                                    singleLine = true,
                                    trailingIcon = {
                                        IconButton(onClick = { showScanner = true }) {
                                            Icon(Icons.Outlined.QrCodeScanner, contentDescription = "Scan QR code")
                                        }
                                    },
                                    modifier = Modifier.fillMaxWidth(),
                                )

                                val req = pendingRequest
                                if (req != null) {
                                    Surface(
                                        shape = RoundedCornerShape(YankRadius.lg),
                                        color = MaterialTheme.colorScheme.surfaceContainerHigh,
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Column(
                                            modifier = Modifier.padding(YankSpace.xl),
                                            verticalArrangement = Arrangement.spacedBy(YankSpace.sm),
                                        ) {
                                            Text(
                                                text = "Confirm on your other device",
                                                fontSize = 13.sp,
                                                color = yankColors.secondaryInk,
                                            )
                                            Text(
                                                text = req.confirmationSpaced,
                                                fontSize = 20.sp,
                                                fontWeight = FontWeight.SemiBold,
                                                fontFamily = FontFamily.Monospace,
                                            )
                                        }
                                    }
                                }

                                Button(
                                    enabled = !busy && serverAddress.isNotBlank() && pairingCode.isNotBlank(),
                                    onClick = {
                                        busy = true
                                        errorText = null
                                        scope.launch {
                                            runCatching { syncEngine.startPairingJoin(serverAddress, pairingCode) }
                                                .onSuccess {
                                                    pendingRequest = it
                                                    busy = false
                                                }
                                                .onFailure {
                                                    errorText = it.message ?: "Invalid pairing code"
                                                    busy = false
                                                }
                                        }
                                    },
                                    shape = RoundedCornerShape(YankRadius.md),
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = yankColors.accentFill,
                                        contentColor = yankColors.onAccentFill,
                                    ),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 48.dp),
                                ) {
                                    Text(if (pendingRequest != null) "Waiting for approval…" else "Join account")
                                }
                            }

                            JoinMode.NEW -> {
                                OutlinedTextField(
                                    value = enrolToken,
                                    onValueChange = { enrolToken = it },
                                    label = { Text("Enrolment token") },
                                    singleLine = true,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                                Button(
                                    enabled = !busy && serverAddress.isNotBlank() && enrolToken.isNotBlank(),
                                    onClick = {
                                        busy = true
                                        errorText = null
                                        scope.launch {
                                            runCatching { syncEngine.createAccount(serverAddress, enrolToken) }
                                                .onSuccess {
                                                    busy = false
                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                                }
                                                .onFailure {
                                                    errorText = it.message ?: "Could not create account"
                                                    busy = false
                                                }
                                        }
                                    },
                                    shape = RoundedCornerShape(YankRadius.md),
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = yankColors.accentFill,
                                        contentColor = yankColors.onAccentFill,
                                    ),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 48.dp),
                                ) {
                                    Text(if (busy) "Creating…" else "Create account")
                                }
                            }

                            JoinMode.RECOVER -> {
                                OutlinedTextField(
                                    value = recoveryKeyInput,
                                    onValueChange = { recoveryKeyInput = it },
                                    label = { Text("Recovery key") },
                                    minLines = 2,
                                    modifier = Modifier.fillMaxWidth(),
                                )
                                Button(
                                    enabled = !busy && serverAddress.isNotBlank() && recoveryKeyInput.isNotBlank(),
                                    onClick = {
                                        busy = true
                                        errorText = null
                                        scope.launch {
                                            runCatching { syncEngine.recoverAccount(serverAddress, recoveryKeyInput) }
                                                .onSuccess {
                                                    busy = false
                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                                }
                                                .onFailure {
                                                    errorText = it.message ?: "Recovery failed"
                                                    busy = false
                                                }
                                        }
                                    },
                                    shape = RoundedCornerShape(YankRadius.md),
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = yankColors.accentFill,
                                        contentColor = yankColors.onAccentFill,
                                    ),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 48.dp),
                                ) {
                                    Text(if (busy) "Connecting…" else "Recover account")
                                }
                            }
                        }

                        if (errorText != null) {
                            Text(
                                text = errorText.orEmpty(),
                                color = yankColors.danger,
                                fontSize = 14.sp,
                            )
                        }
                    }
                }
            } else {
                item {
                    ListItem(
                        headlineContent = { Text(syncState.statusText) },
                        supportingContent = {
                            Text(syncState.errorMessage ?: syncState.serverAddress)
                        },
                        trailingContent = {
                            OutlinedButton(
                                enabled = !syncState.isSyncing,
                                onClick = {
                                    scope.launch {
                                        syncEngine.syncNow()
                                        try {
                                            inboxTokens = syncEngine.listInboxTokens()
                                            inboxError = null
                                        } catch (cancelled: CancellationException) {
                                            throw cancelled
                                        } catch (error: Exception) {
                                            Log.w(SYNC_SCREEN_TAG, "Failed to refresh inbox tokens: ${error.message}", error)
                                            inboxError = error.message ?: "Could not load inbox tokens"
                                        }
                                    }
                                },
                            ) {
                                Text(if (syncState.isSyncing) "Syncing…" else "Sync now")
                            }
                        },
                    )
                }

                item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }

                item {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        OutlinedTextField(
                            value = webClientAddress,
                            onValueChange = { next ->
                                webClientAddress = next
                                webClientError = null
                                if (next.isBlank()) {
                                    syncEngine.updateWebClientAddress("")
                                }
                            },
                            label = { Text("Web client address") },
                            placeholder = { Text("https://yank.example.com") },
                            singleLine = true,
                            isError = webClientError != null,
                            trailingIcon = {
                                TextButton(
                                    onClick = {
                                        webClientError = syncEngine.updateWebClientAddress(webClientAddress)
                                    },
                                ) {
                                    Text("Save")
                                }
                            },
                            modifier = Modifier.fillMaxWidth(),
                        )
                        if (webClientError != null) {
                            Text(
                                text = webClientError.orEmpty(),
                                color = yankColors.danger,
                                fontSize = 13.sp,
                            )
                        }
                    }
                }

                item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }

                item {
                    RequestHeadersSection(
                        names = headerNames,
                        address = headerAddress,
                        syncEngine = syncEngine,
                        horizontalPadding = 16.dp,
                        onChanged = { headerNames = it },
                        onOpenDialog = { headerDialog = HeaderDialog(it) },
                    )
                }

                item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }

                item {
                    ListItem(
                        headlineContent = { Text("Add a device") },
                        supportingContent = { Text("Show QR and pairing code") },
                        trailingContent = {
                            TextButton(
                                onClick = {
                                    scope.launch {
                                        runCatching { syncEngine.startPairingOffer() }
                                            .onSuccess { offer ->
                                                activeOffer = offer
                                                offerConfirmationInput = ""
                                                offerStatus = null
                                                offerWaitingForDevice = false
                                                offerExpired = false
                                            }
                                            .onFailure { error ->
                                                errorText = error.message ?: "Could not start pairing"
                                            }
                                    }
                                },
                            ) {
                                Text("Show code")
                            }
                        },
                    )
                }

                if (unimportedLocalClips > 0) {
                    item {
                        ListItem(
                            headlineContent = { Text("Local clips") },
                            supportingContent = {
                                Text(
                                    if (unimportedLocalClips == 1) {
                                        "1 clip on this phone is not in this account"
                                    } else {
                                        "$unimportedLocalClips clips on this phone are not in this account"
                                    },
                                )
                            },
                            trailingContent = {
                                TextButton(
                                    onClick = {
                                        scope.launch {
                                            syncEngine.importLocalClipsToCurrentAccount()
                                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                        }
                                    },
                                ) {
                                    Text("Import")
                                }
                            },
                        )
                    }
                }

                item {
                    ListItem(
                        headlineContent = { Text("Recovery key") },
                        supportingContent = {
                            Text(
                                if (syncState.pendingRecoveryKey != null) "Not saved yet" else "Saved",
                            )
                        },
                        trailingContent = {
                            TextButton(onClick = { showRecoverySheet = true }) {
                                Text("View")
                            }
                        },
                    )
                }

                if (syncState.devices.isNotEmpty()) {
                    item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
                    item {
                        Text(
                            text = "Devices",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = yankColors.accentForeground,
                            modifier = Modifier.padding(start = YankSpace.xl, top = YankSpace.xl, bottom = YankSpace.xs),
                        )
                    }
                    items(syncState.devices.size) { index ->
                        val device = syncState.devices[index]
                        ListItem(
                            headlineContent = {
                                Text(if (device.isCurrentDevice) "${device.name} (this phone)" else device.name)
                            },
                            supportingContent = { Text(formatPlatformLabel(device.platform)) },
                        )
                    }
                }

                item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
                item {
                    Column(modifier = Modifier.fillMaxWidth()) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(
                                text = "Inbox tokens",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = yankColors.accentForeground,
                            )
                            TextButton(onClick = { showNewTokenDialog = true }) {
                                Text("Create token")
                            }
                        }
                        if (inboxError != null) {
                            Text(
                                text = inboxError.orEmpty(),
                                color = yankColors.danger,
                                fontSize = 13.sp,
                                modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                            )
                        }
                    }
                }
                items(inboxTokens.size) { index ->
                    val token = inboxTokens[index]
                    ListItem(
                        headlineContent = { Text(token.name) },
                        supportingContent = { Text(token.kind) },
                        trailingContent = {
                            IconButton(
                                onClick = {
                                    scope.launch {
                                        try {
                                            syncEngine.deleteInboxToken(token.id)
                                            inboxTokens = syncEngine.listInboxTokens()
                                            inboxError = null
                                        } catch (cancelled: CancellationException) {
                                            throw cancelled
                                        } catch (error: Exception) {
                                            Log.w(SYNC_SCREEN_TAG, "Failed to revoke inbox token: ${error.message}", error)
                                            inboxError = error.message ?: "Could not revoke token"
                                        }
                                    }
                                },
                            ) {
                                Icon(Icons.Outlined.Delete, contentDescription = "Revoke token", tint = yankColors.danger)
                            }
                        },
                    )
                }

                item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
                item {
                    ListItem(
                        headlineContent = { Text("Disconnect", color = yankColors.danger) },
                        supportingContent = { Text("Your local clips stay on this phone") },
                        modifier = Modifier
                            .padding(top = YankSpace.xs)
                            .clickable { showDisconnectConfirm = true },
                    )
                }
            }
        }
    }

    val unconfirmedKey = syncState.pendingRecoveryKey
    if (unconfirmedKey != null || showRecoverySheet) {
        val keyText = unconfirmedKey ?: syncEngine.currentRecoveryKey().orEmpty()
        RecoveryKeyDialog(
            recoveryKey = keyText,
            requiresHoldConfirm = unconfirmedKey != null,
            onCopy = {
                ClipboardCapture.copyPlainText(context, repository, keyText, sensitive = true)
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
            },
            onConfirmed = {
                syncEngine.confirmRecoveryKeySaved()
                showRecoverySheet = false
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
            },
            onDismiss = {
                if (unconfirmedKey == null) showRecoverySheet = false
            },
        )
    }

    val offer = activeOffer
    if (offer != null) {
        val compact = offer.pairingCode.replace("-", "")
        val qrText = "yank-pair:${offer.serverAddress}#$compact"
        val qrBitmap = remember(qrText) { QrCodeBitmap.generate(qrText, 480).asImageBitmap() }
        val closeOffer = {
            activeOffer = null
            offerWaitingForDevice = false
            offerExpired = false
            scope.launch { syncEngine.cancelPairingOffer() }
        }
        AlertDialog(
            onDismissRequest = { closeOffer() },
            title = { Text("Add a device") },
            text = {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Image(
                        bitmap = qrBitmap,
                        contentDescription = "Pairing QR code",
                        modifier = Modifier
                            .size(196.dp)
                            .clip(RoundedCornerShape(YankRadius.md)),
                    )
                    Text(
                        text = offer.pairingCode,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold,
                        fontSize = 14.sp,
                    )
                    OutlinedTextField(
                        value = offerConfirmationInput,
                        onValueChange = { offerConfirmationInput = it },
                        enabled = !offerWaitingForDevice && !offerExpired,
                        label = { Text("Confirmation code") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (offerStatus != null) {
                        Text(offerStatus.orEmpty(), fontSize = 13.sp, color = yankColors.secondaryInk)
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = offerConfirmationInput.isNotBlank() && !offerWaitingForDevice && !offerExpired,
                    onClick = {
                        scope.launch {
                            runCatching { syncEngine.approvePairingOffer(offer, offerConfirmationInput) }
                                .onSuccess { result ->
                                    when (result) {
                                        is PairingApprovalResult.Paired -> {
                                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                            activeOffer = null
                                            offerWaitingForDevice = false
                                        }
                                        PairingApprovalResult.WaitingForDevice -> {
                                            offerWaitingForDevice = true
                                            offerStatus = "Approved. Waiting for the other device to finish…"
                                        }
                                        PairingApprovalResult.NoMatchingRequest -> {
                                            offerStatus = "No matching request yet. Try again."
                                        }
                                    }
                                }
                                .onFailure { error ->
                                    if (error is PairingExpiredException) {
                                        offerExpired = true
                                        offerWaitingForDevice = false
                                    }
                                    offerStatus = error.message ?: "Approval failed"
                                }
                        }
                    },
                ) {
                    Text(if (offerWaitingForDevice) "Waiting…" else "Approve")
                }
            },
            dismissButton = {
                TextButton(onClick = { closeOffer() }) {
                    Text("Close")
                }
            },
        )
    }

    if (showNewTokenDialog) {
        var tokenName by remember { mutableStateOf("") }
        var tokenKind by remember { mutableStateOf("webhook") }
        AlertDialog(
            onDismissRequest = { showNewTokenDialog = false },
            title = { Text("New inbox token") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(YankSpace.lg)) {
                    OutlinedTextField(
                        value = tokenName,
                        onValueChange = { tokenName = it },
                        label = { Text("Name") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { tokenKind = "webhook" }) {
                            Text(if (tokenKind == "webhook") "Webhook ✓" else "Webhook")
                        }
                        OutlinedButton(onClick = { tokenKind = "agent" }) {
                            Text(if (tokenKind == "agent") "Agent ✓" else "Agent")
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = tokenName.isNotBlank(),
                    onClick = {
                        showNewTokenDialog = false
                        scope.launch {
                            try {
                                val created = syncEngine.createInboxToken(tokenName.trim(), tokenKind)
                                createdTokenValue = created.token
                                inboxTokens = syncEngine.listInboxTokens()
                                inboxError = null
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SYNC_SCREEN_TAG, "Failed to create inbox token: ${error.message}", error)
                                inboxError = error.message ?: "Could not create token"
                            }
                        }
                    },
                ) {
                    Text("Create")
                }
            },
            dismissButton = {
                TextButton(onClick = { showNewTokenDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    val tokenToDisplay = createdTokenValue
    if (tokenToDisplay != null) {
        AlertDialog(
            onDismissRequest = { createdTokenValue = null },
            title = { Text("Send key") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "Shown once. This send key is for the webhook or agent you just created. Copy and store it now.",
                        fontSize = 13.sp,
                        color = yankColors.secondaryInk,
                    )
                    Text(
                        tokenToDisplay,
                        fontFamily = FontFamily.Monospace,
                        fontSize = 13.sp,
                        modifier = Modifier
                            .heightIn(max = 160.dp)
                            .verticalScroll(rememberScrollState()),
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        ClipboardCapture.copyPlainText(context, repository, tokenToDisplay, sensitive = true)
                        createdTokenValue = null
                    },
                ) {
                    Text("Copy")
                }
            },
            dismissButton = {
                TextButton(onClick = { createdTokenValue = null }) {
                    Text("Close")
                }
            },
        )
    }

    if (showDisconnectConfirm) {
        AlertDialog(
            onDismissRequest = { showDisconnectConfirm = false },
            title = { Text("Disconnect sync?") },
            text = { Text("Your local clips stay on this phone.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        showDisconnectConfirm = false
                        scope.launch { syncEngine.disconnect() }
                    },
                ) {
                    Text("Disconnect", color = yankColors.danger)
                }
            },
            dismissButton = {
                TextButton(onClick = { showDisconnectConfirm = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    val openHeaderDialog = headerDialog
    if (openHeaderDialog != null) {
        RequestHeaderDialog(
            index = openHeaderDialog.index,
            address = headerAddress,
            syncEngine = syncEngine,
            onSaved = {
                headerNames = syncEngine.requestHeaderNames(headerAddress)
                headerDialog = null
            },
            onDismiss = { headerDialog = null },
        )
    }
}

@Composable
private fun RequestHeadersSection(
    names: List<String>,
    address: String,
    syncEngine: SyncEngine,
    horizontalPadding: Dp,
    onChanged: (List<String>) -> Unit,
    onOpenDialog: (Int?) -> Unit,
) {
    val yankColors = LocalYankColors.current
    var removeError by remember(address) { mutableStateOf<String?>(null) }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = horizontalPadding),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = "Headers",
                fontSize = 13.sp,
                fontWeight = FontWeight.SemiBold,
                color = yankColors.accentForeground,
            )
            TextButton(
                enabled = address.isNotBlank() && names.size < SyncRequestHeaders.MAX_COUNT,
                onClick = { onOpenDialog(null) },
            ) {
                Text("Add")
            }
        }
        names.forEachIndexed { index, name ->
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = name,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                IconButton(onClick = { onOpenDialog(index) }) {
                    Icon(Icons.Outlined.Edit, contentDescription = "Edit header")
                }
                IconButton(
                    onClick = {
                        removeError = runCatching { syncEngine.removeRequestHeader(address, index) }
                            .exceptionOrNull()
                            ?.let { it.message ?: "Could not remove that header." }
                        onChanged(syncEngine.requestHeaderNames(address))
                    },
                ) {
                    Icon(
                        Icons.Outlined.Delete,
                        contentDescription = "Remove header",
                        tint = yankColors.danger,
                    )
                }
            }
        }
        Text(
            text = "Sent with every request to this server.",
            fontSize = 13.sp,
            color = yankColors.secondaryInk,
        )
        removeError?.let {
            Text(text = it, fontSize = 13.sp, color = yankColors.danger)
        }
    }
}

private class HeaderDialog(val index: Int?)

@Composable
private fun RequestHeaderDialog(
    index: Int?,
    address: String,
    syncEngine: SyncEngine,
    onSaved: () -> Unit,
    onDismiss: () -> Unit,
) {
    val yankColors = LocalYankColors.current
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
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = {
                        name = it
                        errorText = null
                    },
                    label = { Text("Name") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = value,
                    onValueChange = {
                        value = it
                        errorText = null
                    },
                    label = { Text("Value") },
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { password() },
                )
                if (errorText != null) {
                    Text(
                        text = errorText.orEmpty(),
                        color = yankColors.danger,
                        fontSize = 13.sp,
                    )
                }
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

@Composable
private fun RecoveryKeyDialog(
    recoveryKey: String,
    requiresHoldConfirm: Boolean,
    onCopy: () -> Unit,
    onConfirmed: () -> Unit,
    onDismiss: () -> Unit,
) {
    val yankColors = LocalYankColors.current
    val reduceMotion = LocalReduceMotion.current
    var holdProgress by remember { mutableFloatStateOf(0f) }
    var holding by remember { mutableStateOf(false) }

    LaunchedEffect(holding) {
        if (!holding) {
            holdProgress = 0f
            return@LaunchedEffect
        }
        val steps = 30
        for (i in 1..steps) {
            delay(30L)
            holdProgress = i / steps.toFloat()
        }
        holding = false
        onConfirmed()
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text("Recovery key") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(
                    text = "Store this key somewhere safe. The server cannot recover it.",
                    fontSize = 14.sp,
                    color = yankColors.secondaryInk,
                )
                val formattedKey = remember(recoveryKey) {
                    recoveryKey.split("-").chunked(3).joinToString("\n") { it.joinToString("-") }
                }
                Surface(
                    shape = RoundedCornerShape(YankRadius.lg),
                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        text = formattedKey,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold,
                        fontSize = 14.sp,
                        lineHeight = 22.sp,
                        modifier = Modifier.padding(YankSpace.xl),
                    )
                }
                OutlinedButton(
                    onClick = onCopy,
                    shape = RoundedCornerShape(YankRadius.md),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp),
                ) {
                    Icon(Icons.Outlined.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(modifier = Modifier.size(YankSpace.md))
                    Text("Copy")
                }
                if (requiresHoldConfirm) {
                    val holdBg = if (reduceMotion) {
                        yankColors.accentFill
                    } else {
                        MaterialTheme.colorScheme.surfaceContainerHighest
                    }
                    val holdTextColor = if (reduceMotion || holdProgress > 0.5f) {
                        yankColors.onAccentFill
                    } else {
                        MaterialTheme.colorScheme.onSurface
                    }
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(48.dp)
                            .clip(RoundedCornerShape(YankRadius.md))
                            .background(holdBg)
                            .pointerInput(reduceMotion) {
                                detectTapGestures(
                                    onTap = { if (reduceMotion) onConfirmed() },
                                    onPress = {
                                        if (!reduceMotion) {
                                            holding = true
                                            tryAwaitRelease()
                                            holding = false
                                        }
                                    },
                                )
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        if (!reduceMotion) {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth(holdProgress)
                                    .height(48.dp)
                                    .align(Alignment.CenterStart)
                                    .background(yankColors.accentFill),
                            )
                        }
                        Text(
                            text = if (reduceMotion) "I saved it" else "Hold — I saved it",
                            fontWeight = FontWeight.SemiBold,
                            color = holdTextColor,
                        )
                    }
                }
            }
        },
        confirmButton = {
            if (!requiresHoldConfirm) {
                TextButton(onClick = onDismiss) {
                    Text("Done")
                }
            }
        },
    )
}

private fun formatPlatformLabel(raw: String): String = when (raw) {
    "macOS" -> "Mac"
    "iOS" -> "iPhone"
    "windows" -> "Windows"
    "android" -> "Android"
    "linux" -> "Linux"
    "web" -> "Browser"
    else -> raw.ifBlank { "Device" }
}
