// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.sync

import android.os.SystemClock
import android.util.Log
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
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
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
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
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.password
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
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
import com.thepatientzero.yank.ui.components.CopiedCapsule
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.net.SocketTimeoutException
import java.util.Locale

private const val SYNC_SCREEN_TAG = "YankSyncScreen"
private const val HOLD_CONFIRM_DURATION_MS = 900L
private const val HOLD_TICK_MS = 16L
private const val COPY_FEEDBACK_MS = 2000L
private const val CAPSULE_DURATION_MS = 1500L
private const val COUNTDOWN_TICK_MS = 1000L
private const val PAIRING_POLL_MS = 1500L
private const val RECOVERY_PASTE_PREFIX = "Yank recovery key for "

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
    val focusManager = LocalFocusManager.current
    val scope = rememberCoroutineScope()
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var mode by remember { mutableStateOf(JoinMode.PAIR) }
    var serverAddress by remember { mutableStateOf(syncState.serverAddress) }
    var webClientAddress by remember(syncState.webClientAddress) { mutableStateOf(syncState.webClientAddress) }
    var webClientError by remember { mutableStateOf<String?>(null) }
    var enrolToken by remember { mutableStateOf("") }
    var showEnrolToken by remember { mutableStateOf(false) }
    var pairingCode by remember { mutableStateOf("") }
    var recoveryKeyInput by remember { mutableStateOf("") }
    var showRecoveryInput by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }
    var pairingJoinToken by remember { mutableIntStateOf(0) }
    var pairingJoinBusyToken by remember { mutableIntStateOf(0) }
    var pairingJoinJob by remember { mutableStateOf<Job?>(null) }
    var pairingPollJob by remember { mutableStateOf<Job?>(null) }

    var showScanner by remember { mutableStateOf(false) }
    var pendingRequest by remember { mutableStateOf<PairingRequestState?>(null) }
    var confirmationCopiedNonce by remember { mutableIntStateOf(0) }
    var confirmationCopied by remember { mutableStateOf(false) }
    var confirmationCopyError by remember { mutableStateOf<String?>(null) }

    var startingOffer by remember { mutableStateOf(false) }
    var offerStartError by remember { mutableStateOf<String?>(null) }
    var activeOffer by remember { mutableStateOf<PairingOffer?>(null) }
    var offerConfirmationInput by remember { mutableStateOf("") }
    var offerStatus by remember { mutableStateOf<String?>(null) }
    var offerWaitingForDevice by remember { mutableStateOf(false) }
    var offerExpired by remember { mutableStateOf(false) }
    var offerCodeCopied by remember { mutableStateOf(false) }
    var offerCodeCopyNonce by remember { mutableIntStateOf(0) }

    var nowEpochSec by remember { mutableLongStateOf(System.currentTimeMillis() / 1000L) }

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
    var creatingToken by remember { mutableStateOf(false) }
    var createdTokenValue by remember { mutableStateOf<String?>(null) }
    var tokenToRevoke by remember { mutableStateOf<InboxTokenInfo?>(null) }

    var capsuleVisible by remember { mutableStateOf(false) }
    var capsuleLabel by remember { mutableStateOf("Saved") }
    var capsuleIsError by remember { mutableStateOf(false) }
    var capsuleNonce by remember { mutableIntStateOf(0) }

    fun showCapsule(label: String, isError: Boolean = false) {
        capsuleLabel = label
        capsuleIsError = isError
        capsuleNonce += 1
    }

    LaunchedEffect(capsuleNonce) {
        if (capsuleNonce > 0) {
            capsuleVisible = true
            delay(CAPSULE_DURATION_MS)
            capsuleVisible = false
        }
    }

    LaunchedEffect(confirmationCopiedNonce) {
        if (confirmationCopiedNonce > 0) {
            confirmationCopied = true
            delay(COPY_FEEDBACK_MS)
            confirmationCopied = false
        }
    }

    LaunchedEffect(offerCodeCopyNonce) {
        if (offerCodeCopyNonce > 0) {
            offerCodeCopied = true
            delay(COPY_FEEDBACK_MS)
            offerCodeCopied = false
        }
    }

    LaunchedEffect(pendingRequest != null, activeOffer != null) {
        if (pendingRequest == null && activeOffer == null) return@LaunchedEffect
        while (isActive) {
            nowEpochSec = System.currentTimeMillis() / 1000L
            delay(COUNTDOWN_TICK_MS)
        }
    }

    LaunchedEffect(headerAddress) {
        headerNames = syncEngine.requestHeaderNames(headerAddress)
    }

    LaunchedEffect(syncState.connected) {
        headerDialog = null
        offerStartError = null
        errorText = null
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

    DisposableEffect(syncEngine) {
        onDispose {
            syncEngine.cancelPairingJoin()
        }
    }

    fun abandonPairingJoin() {
        pairingJoinToken += 1
        syncEngine.cancelPairingJoin()
        pairingJoinJob?.cancel()
        pairingJoinJob = null
        pairingPollJob?.cancel()
        pairingPollJob = null
        pendingRequest = null
        if (pairingJoinBusyToken != 0) {
            pairingJoinBusyToken = 0
            busy = false
        }
    }

    fun pairingJoinStillCurrent(token: Int, targetAddress: String, targetCode: String): Boolean {
        return token == pairingJoinToken &&
            serverAddress == targetAddress &&
            pairingCode == targetCode &&
            mode == JoinMode.PAIR
    }

    fun releasePairingJoinBusy(token: Int) {
        if (pairingJoinBusyToken == token) {
            pairingJoinBusyToken = 0
            busy = false
        }
    }

    fun startPairingPoll(req: PairingRequestState, token: Int, generation: Long) {
        pairingPollJob?.cancel()
        pairingPollJob = scope.launch {
            while (isActive && token == pairingJoinToken) {
                if (System.currentTimeMillis() / 1000L >= req.expiresAt) {
                    if (token == pairingJoinToken) {
                        errorText = "Pairing code expired. Ask for a new code."
                        pendingRequest = null
                    }
                    break
                }
                delay(PAIRING_POLL_MS)
                if (!isActive || token != pairingJoinToken) break
                if (System.currentTimeMillis() / 1000L >= req.expiresAt) {
                    if (token == pairingJoinToken) {
                        errorText = "Pairing code expired. Ask for a new code."
                        pendingRequest = null
                    }
                    break
                }
                try {
                    val joined = syncEngine.pollPairingJoin(req, generation)
                    if (!isActive || token != pairingJoinToken) break
                    if (joined) {
                        pendingRequest = null
                        errorText = null
                        performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        break
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (expired: PairingExpiredException) {
                    if (token == pairingJoinToken) {
                        errorText = expired.message ?: "Pairing code expired. Ask for a new code."
                        pendingRequest = null
                    }
                    break
                } catch (timeout: SocketTimeoutException) {
                    Log.w(SYNC_SCREEN_TAG, "Pairing poll timed out, retrying: ${timeout.message}")
                } catch (error: Exception) {
                    Log.w(SYNC_SCREEN_TAG, "Pairing failed: ${error.message}", error)
                    if (token == pairingJoinToken) {
                        errorText = error.message ?: "Pairing failed"
                        pendingRequest = null
                    }
                    break
                }
            }
        }
    }

    fun submitPairingJoin(targetAddress: String, targetCode: String) {
        if (busy || targetAddress.isBlank() || targetCode.isBlank()) return
        val token = pairingJoinToken + 1
        val generation = syncEngine.beginPairingJoin()
        pairingJoinToken = token
        pairingJoinBusyToken = token
        pairingJoinJob?.cancel()
        pairingPollJob?.cancel()
        pairingPollJob = null
        pendingRequest = null
        busy = true
        errorText = null
        confirmationCopyError = null
        pairingJoinJob = scope.launch {
            try {
                val request = syncEngine.startPairingJoin(targetAddress, targetCode)
                if (!isActive || !pairingJoinStillCurrent(token, targetAddress, targetCode)) {
                    releasePairingJoinBusy(token)
                    return@launch
                }
                pendingRequest = request
                nowEpochSec = System.currentTimeMillis() / 1000L
                releasePairingJoinBusy(token)
                startPairingPoll(request, token, generation)
            } catch (cancelled: CancellationException) {
                releasePairingJoinBusy(token)
                throw cancelled
            } catch (error: Exception) {
                if (!isActive || token != pairingJoinToken) {
                    releasePairingJoinBusy(token)
                    return@launch
                }
                errorText = error.message ?: "Invalid pairing code"
                releasePairingJoinBusy(token)
            }
        }
    }

    fun requestNewPairingOffer() {
        if (startingOffer) return
        startingOffer = true
        offerStartError = null
        scope.launch {
            runCatching { syncEngine.startPairingOffer() }
                .onSuccess { offer ->
                    startingOffer = false
                    offerStartError = null
                    activeOffer = offer
                    nowEpochSec = System.currentTimeMillis() / 1000L
                    offerConfirmationInput = ""
                    offerStatus = null
                    offerWaitingForDevice = false
                    offerExpired = false
                    offerCodeCopied = false
                }
                .onFailure { error ->
                    startingOffer = false
                    if (activeOffer != null) {
                        offerStatus = error.message ?: "Could not generate a new code"
                    } else {
                        offerStartError = error.message ?: "Could not start pairing"
                    }
                }
        }
    }

    fun saveWebClientAddress() {
        focusManager.clearFocus()
        val err = syncEngine.updateWebClientAddress(webClientAddress)
        webClientError = err
        if (err == null) {
            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
            showCapsule("Saved")
        }
    }

    LaunchedEffect(activeOffer, offerWaitingForDevice) {
        val offer = activeOffer ?: return@LaunchedEffect
        while (isActive) {
            val currentSec = System.currentTimeMillis() / 1000L
            if (currentSec >= offer.expiresAt) {
                offerExpired = true
                offerWaitingForDevice = false
                offerStatus = "Pairing code expired."
                syncEngine.cancelPairingOffer()
                break
            }
            delay(PAIRING_POLL_MS)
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
                offerStatus = expired.message ?: "Pairing code expired."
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
                abandonPairingJoin()
                serverAddress = scanned.serverAddress
                pairingCode = scanned.pairingCode
                mode = JoinMode.PAIR
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                submitPairingJoin(scanned.serverAddress, scanned.pairingCode)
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
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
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
                                            if (mode != item) {
                                                abandonPairingJoin()
                                            }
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
                                onValueChange = { next ->
                                    abandonPairingJoin()
                                    val parsedRecovery = extractPastedRecoveryNote(next)
                                    if (parsedRecovery != null) {
                                        serverAddress = parsedRecovery.first
                                        recoveryKeyInput = parsedRecovery.second
                                        mode = JoinMode.RECOVER
                                    } else {
                                        serverAddress = next
                                    }
                                    errorText = null
                                },
                                label = { Text("Server address") },
                                placeholder = { Text("https://sync.example.com") },
                                singleLine = true,
                                keyboardOptions = KeyboardOptions(
                                    keyboardType = KeyboardType.Uri,
                                    autoCorrectEnabled = false,
                                ),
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
                                        onValueChange = {
                                            abandonPairingJoin()
                                            pairingCode = it
                                            errorText = null
                                        },
                                        label = { Text("Pairing code") },
                                        singleLine = true,
                                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false),
                                        trailingIcon = {
                                            IconButton(
                                                enabled = !busy && pendingRequest == null,
                                                onClick = { showScanner = true },
                                            ) {
                                                Icon(Icons.Outlined.QrCodeScanner, contentDescription = "Scan QR code")
                                            }
                                        },
                                        modifier = Modifier.fillMaxWidth(),
                                    )

                                    val req = pendingRequest
                                    if (req != null) {
                                        val remainingSec = (req.expiresAt - nowEpochSec).coerceAtLeast(0L)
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
                                                    fontSize = YankTypeScale.body,
                                                    color = yankColors.secondaryInk,
                                                )
                                                Text(
                                                    text = req.confirmationSpaced,
                                                    fontSize = YankTypeScale.stat,
                                                    fontWeight = FontWeight.SemiBold,
                                                    fontFamily = FontFamily.Monospace,
                                                )
                                                Text(
                                                    text = if (remainingSec > 0L) {
                                                        "Waiting · expires in ${formatCountdown(remainingSec)}"
                                                    } else {
                                                        "Pairing code expired"
                                                    },
                                                    fontSize = YankTypeScale.body,
                                                    color = yankColors.secondaryInk,
                                                )
                                                Row(
                                                    horizontalArrangement = Arrangement.spacedBy(YankSpace.md),
                                                    verticalAlignment = Alignment.CenterVertically,
                                                ) {
                                                    OutlinedButton(
                                                        onClick = {
                                                            if (
                                                                ClipboardCapture.copyPlainText(
                                                                    context,
                                                                    repository,
                                                                    req.confirmation,
                                                                    sensitive = true,
                                                                )
                                                            ) {
                                                                confirmationCopyError = null
                                                                confirmationCopiedNonce += 1
                                                                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                                            } else {
                                                                confirmationCopyError = "Could not copy confirmation code."
                                                                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                                            }
                                                        },
                                                        shape = RoundedCornerShape(YankRadius.md),
                                                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                                                    ) {
                                                        Icon(
                                                            imageVector = if (confirmationCopied) {
                                                                Icons.Outlined.Check
                                                            } else {
                                                                Icons.Outlined.ContentCopy
                                                            },
                                                            contentDescription = null,
                                                            modifier = Modifier.size(16.dp),
                                                        )
                                                        Spacer(modifier = Modifier.size(YankSpace.sm))
                                                        Text(if (confirmationCopied) "Copied" else "Copy")
                                                    }
                                                    TextButton(
                                                        onClick = { abandonPairingJoin() },
                                                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                                                    ) {
                                                        Text("Cancel")
                                                    }
                                                }
                                                if (confirmationCopyError != null) {
                                                    Text(
                                                        text = confirmationCopyError.orEmpty(),
                                                        fontSize = YankTypeScale.body,
                                                        color = yankColors.danger,
                                                    )
                                                }
                                            }
                                        }
                                    }

                                    Button(
                                        enabled = !busy && pendingRequest == null && serverAddress.isNotBlank() && pairingCode.isNotBlank(),
                                        onClick = { submitPairingJoin(serverAddress, pairingCode) },
                                        shape = RoundedCornerShape(YankRadius.md),
                                        colors = ButtonDefaults.buttonColors(
                                            containerColor = yankColors.accentFill,
                                            contentColor = yankColors.onAccentFill,
                                        ),
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = YankControlTarget.touch),
                                    ) {
                                        Text(
                                            when {
                                                pendingRequest != null -> "Waiting for approval…"
                                                busy -> "Joining…"
                                                else -> "Join account"
                                            },
                                        )
                                    }
                                }

                                JoinMode.NEW -> {
                                    OutlinedTextField(
                                        value = enrolToken,
                                        onValueChange = {
                                            enrolToken = it
                                            errorText = null
                                        },
                                        label = { Text("Enrolment token") },
                                        singleLine = true,
                                        visualTransformation = if (showEnrolToken) {
                                            VisualTransformation.None
                                        } else {
                                            PasswordVisualTransformation()
                                        },
                                        keyboardOptions = KeyboardOptions(
                                            keyboardType = KeyboardType.Password,
                                            autoCorrectEnabled = false,
                                        ),
                                        trailingIcon = {
                                            IconButton(onClick = { showEnrolToken = !showEnrolToken }) {
                                                Icon(
                                                    imageVector = if (showEnrolToken) {
                                                        Icons.Outlined.VisibilityOff
                                                    } else {
                                                        Icons.Outlined.Visibility
                                                    },
                                                    contentDescription = if (showEnrolToken) "Hide token" else "Show token",
                                                )
                                            }
                                        },
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .semantics { if (!showEnrolToken) password() },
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
                                            .heightIn(min = YankControlTarget.touch),
                                    ) {
                                        Text(if (busy) "Creating…" else "Create account")
                                    }
                                }

                                JoinMode.RECOVER -> {
                                    OutlinedTextField(
                                        value = recoveryKeyInput,
                                        onValueChange = { next ->
                                            val parsed = extractPastedRecoveryNote(next)
                                            if (parsed != null) {
                                                serverAddress = parsed.first
                                                recoveryKeyInput = parsed.second
                                            } else {
                                                recoveryKeyInput = next.replace('\n', ' ')
                                            }
                                            errorText = null
                                        },
                                        label = { Text("Recovery key") },
                                        singleLine = !showRecoveryInput,
                                        minLines = if (showRecoveryInput) 2 else 1,
                                        visualTransformation = if (showRecoveryInput) {
                                            VisualTransformation.None
                                        } else {
                                            PasswordVisualTransformation()
                                        },
                                        keyboardOptions = KeyboardOptions(
                                            keyboardType = KeyboardType.Password,
                                            autoCorrectEnabled = false,
                                        ),
                                        trailingIcon = {
                                            IconButton(onClick = { showRecoveryInput = !showRecoveryInput }) {
                                                Icon(
                                                    imageVector = if (showRecoveryInput) {
                                                        Icons.Outlined.VisibilityOff
                                                    } else {
                                                        Icons.Outlined.Visibility
                                                    },
                                                    contentDescription = if (showRecoveryInput) {
                                                        "Hide recovery key"
                                                    } else {
                                                        "Show recovery key"
                                                    },
                                                )
                                            }
                                        },
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .semantics { if (!showRecoveryInput) password() },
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
                                            .heightIn(min = YankControlTarget.touch),
                                    ) {
                                        Text(if (busy) "Connecting…" else "Recover account")
                                    }
                                }
                            }

                            if (errorText != null) {
                                Text(
                                    text = errorText.orEmpty(),
                                    color = yankColors.danger,
                                    fontSize = YankTypeScale.input,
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

                    item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }

                    item {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = YankSpace.xl, vertical = YankSpace.lg),
                            verticalArrangement = Arrangement.spacedBy(YankSpace.md),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(YankSpace.md),
                            ) {
                                OutlinedTextField(
                                    value = webClientAddress,
                                    onValueChange = { next ->
                                        webClientAddress = next
                                        webClientError = null
                                    },
                                    label = { Text("Web client address") },
                                    placeholder = { Text("https://yank.example.com") },
                                    singleLine = true,
                                    isError = webClientError != null,
                                    keyboardOptions = KeyboardOptions(
                                        keyboardType = KeyboardType.Uri,
                                        autoCorrectEnabled = false,
                                        imeAction = ImeAction.Done,
                                    ),
                                    keyboardActions = KeyboardActions(
                                        onDone = { saveWebClientAddress() },
                                    ),
                                    modifier = Modifier.weight(1f),
                                )
                                OutlinedButton(
                                    enabled = webClientAddress.trim() != syncState.webClientAddress,
                                    onClick = { saveWebClientAddress() },
                                    shape = RoundedCornerShape(YankRadius.md),
                                    modifier = Modifier.heightIn(min = YankControlTarget.touch),
                                ) {
                                    Text("Save")
                                }
                            }
                            if (webClientError != null) {
                                Text(
                                    text = webClientError.orEmpty(),
                                    color = yankColors.danger,
                                    fontSize = YankTypeScale.body,
                                )
                            }
                        }
                    }

                    item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }

                    item {
                        RequestHeadersSection(
                            names = headerNames,
                            address = headerAddress,
                            syncEngine = syncEngine,
                            horizontalPadding = YankSpace.xl,
                            onChanged = { headerNames = it },
                            onOpenDialog = { headerDialog = HeaderDialog(it) },
                        )
                    }

                    item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }

                    item {
                        Column(modifier = Modifier.fillMaxWidth()) {
                            ListItem(
                                headlineContent = { Text("Add a device") },
                                supportingContent = { Text("Show QR and pairing code") },
                                trailingContent = {
                                    TextButton(
                                        enabled = !startingOffer,
                                        onClick = { requestNewPairingOffer() },
                                    ) {
                                        Text(if (startingOffer) "Starting…" else "Show code")
                                    }
                                },
                            )
                            if (offerStartError != null) {
                                Text(
                                    text = offerStartError.orEmpty(),
                                    color = yankColors.danger,
                                    fontSize = YankTypeScale.body,
                                    modifier = Modifier.padding(
                                        start = YankSpace.xl,
                                        end = YankSpace.xl,
                                        bottom = YankSpace.md,
                                    ),
                                )
                            }
                        }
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
                                    if (syncState.pendingRecoveryKey != null) {
                                        "Not saved yet"
                                    } else {
                                        "Shown during account setup"
                                    },
                                )
                            },
                        )
                    }

                    if (syncState.devices.isNotEmpty()) {
                        item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                        item {
                            Text(
                                text = "Devices",
                                fontSize = YankTypeScale.body,
                                fontWeight = FontWeight.SemiBold,
                                color = yankColors.secondaryInk,
                                modifier = Modifier.padding(
                                    start = YankSpace.xl,
                                    top = YankSpace.xl,
                                    bottom = YankSpace.xs,
                                ),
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

                    item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                    item {
                        Column(modifier = Modifier.fillMaxWidth()) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(
                                        start = YankSpace.xl,
                                        end = YankSpace.md,
                                        top = YankSpace.lg,
                                        bottom = YankSpace.xs,
                                    ),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween,
                            ) {
                                Text(
                                    text = "Inbox tokens",
                                    fontSize = YankTypeScale.body,
                                    fontWeight = FontWeight.SemiBold,
                                    color = yankColors.secondaryInk,
                                )
                                TextButton(onClick = { showNewTokenDialog = true }) {
                                    Text("Create token")
                                }
                            }
                            if (inboxError != null) {
                                Text(
                                    text = inboxError.orEmpty(),
                                    color = yankColors.danger,
                                    fontSize = YankTypeScale.body,
                                    modifier = Modifier.padding(horizontal = YankSpace.xl, vertical = YankSpace.xs),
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
                                    onClick = { tokenToRevoke = token },
                                ) {
                                    Icon(
                                        Icons.Outlined.Delete,
                                        contentDescription = "Revoke ${token.name}",
                                        tint = yankColors.danger,
                                    )
                                }
                            },
                        )
                    }

                    item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                    item {
                        ListItem(
                            headlineContent = { Text("Disconnect", color = yankColors.danger) },
                            supportingContent = { Text("Clips already on this phone stay here") },
                            modifier = Modifier
                                .padding(top = YankSpace.xs)
                                .clickable { showDisconnectConfirm = true },
                        )
                    }
                }
            }

            CopiedCapsule(
                visible = capsuleVisible,
                label = capsuleLabel,
                nonce = capsuleNonce,
                isError = capsuleIsError,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = YankSpace.md),
            )
        }
    }

    val unconfirmedKey = syncState.pendingRecoveryKey
    if (unconfirmedKey != null) {
        RecoveryKeyDialog(
            recoveryKey = unconfirmedKey,
            onCopy = {
                val copyPayload = if (syncState.serverAddress.isNotBlank()) {
                    "$RECOVERY_PASTE_PREFIX${syncState.serverAddress}\n$unconfirmedKey"
                } else {
                    unconfirmedKey
                }
                val copied = ClipboardCapture.copyPlainText(context, repository, copyPayload, sensitive = true)
                if (copied) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                } else {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                }
                copied
            },
            onConfirmed = {
                syncEngine.confirmRecoveryKeySaved()
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
            },
        )
    }

    val offer = activeOffer
    if (offer != null) {
        val compact = offer.pairingCode.replace("-", "")
        val qrText = "yank-pair:${offer.serverAddress}#$compact"
        val qrBitmap = remember(qrText) { QrCodeBitmap.generate(qrText, 480).asImageBitmap() }
        val remainingSec = (offer.expiresAt - nowEpochSec).coerceAtLeast(0L)
        val isExpired = offerExpired || remainingSec == 0L
        var offerCopyError by remember(offer.pairingCode) { mutableStateOf<String?>(null) }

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
                    verticalArrangement = Arrangement.spacedBy(YankSpace.lg),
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
                        fontSize = YankTypeScale.input,
                    )
                    Text(
                        text = if (isExpired) "Expired" else "Expires in ${formatCountdown(remainingSec)}",
                        fontSize = YankTypeScale.body,
                        color = if (isExpired) yankColors.danger else yankColors.secondaryInk,
                    )
                    OutlinedButton(
                        onClick = {
                            if (ClipboardCapture.copyPlainText(context, repository, offer.pairingCode, sensitive = true)) {
                                offerCopyError = null
                                offerCodeCopyNonce += 1
                                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                            } else {
                                offerCopyError = "Could not copy pairing code."
                                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                            }
                        },
                        shape = RoundedCornerShape(YankRadius.md),
                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                    ) {
                        Icon(
                            imageVector = if (offerCodeCopied) Icons.Outlined.Check else Icons.Outlined.ContentCopy,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(modifier = Modifier.size(YankSpace.sm))
                        Text(if (offerCodeCopied) "Copied" else "Copy code")
                    }
                    if (offerCopyError != null) {
                        Text(
                            text = offerCopyError.orEmpty(),
                            fontSize = YankTypeScale.body,
                            color = yankColors.danger,
                        )
                    }
                    OutlinedTextField(
                        value = offerConfirmationInput,
                        onValueChange = { offerConfirmationInput = it },
                        enabled = !offerWaitingForDevice && !isExpired,
                        label = { Text("Confirmation code") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (offerStatus != null) {
                        Text(
                            text = offerStatus.orEmpty(),
                            fontSize = YankTypeScale.body,
                            color = yankColors.secondaryInk,
                        )
                    }
                }
            },
            confirmButton = {
                if (isExpired) {
                    TextButton(
                        enabled = !startingOffer,
                        onClick = { requestNewPairingOffer() },
                    ) {
                        Text(if (startingOffer) "Generating…" else "New code")
                    }
                } else {
                    TextButton(
                        enabled = offerConfirmationInput.isNotBlank() && !offerWaitingForDevice,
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
                                                offerStatus = "Approved. Waiting for the other device…"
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
        val kinds = listOf("webhook" to "Webhook", "agent" to "Agent")
        AlertDialog(
            onDismissRequest = { if (!creatingToken) showNewTokenDialog = false },
            title = { Text("New inbox token") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(YankSpace.lg)) {
                    OutlinedTextField(
                        value = tokenName,
                        onValueChange = { tokenName = it },
                        label = { Text("Name") },
                        singleLine = true,
                        enabled = !creatingToken,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                        kinds.forEachIndexed { index, (value, label) ->
                            SegmentedButton(
                                selected = tokenKind == value,
                                onClick = { if (!creatingToken) tokenKind = value },
                                shape = SegmentedButtonDefaults.itemShape(index, kinds.size),
                                enabled = !creatingToken,
                            ) {
                                Text(label)
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(
                    enabled = tokenName.isNotBlank() && !creatingToken,
                    onClick = {
                        creatingToken = true
                        scope.launch {
                            try {
                                val created = syncEngine.createInboxToken(tokenName.trim(), tokenKind)
                                creatingToken = false
                                showNewTokenDialog = false
                                createdTokenValue = created.token
                                inboxTokens = syncEngine.listInboxTokens()
                                inboxError = null
                            } catch (cancelled: CancellationException) {
                                creatingToken = false
                                throw cancelled
                            } catch (error: Exception) {
                                creatingToken = false
                                showNewTokenDialog = false
                                Log.w(SYNC_SCREEN_TAG, "Failed to create inbox token: ${error.message}", error)
                                inboxError = error.message ?: "Could not create token"
                            }
                        }
                    },
                ) {
                    Text(if (creatingToken) "Creating…" else "Create")
                }
            },
            dismissButton = {
                TextButton(
                    enabled = !creatingToken,
                    onClick = { showNewTokenDialog = false },
                ) {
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
                Column(verticalArrangement = Arrangement.spacedBy(YankSpace.md)) {
                    Text(
                        "Shown once. Copy and store this send key now.",
                        fontSize = YankTypeScale.body,
                        color = yankColors.secondaryInk,
                    )
                    Text(
                        tokenToDisplay,
                        fontFamily = FontFamily.Monospace,
                        fontSize = YankTypeScale.body,
                        modifier = Modifier
                            .heightIn(max = 160.dp)
                            .verticalScroll(rememberScrollState()),
                    )
                    if (sendKeyCopyError != null) {
                        Text(
                            text = sendKeyCopyError.orEmpty(),
                            fontSize = YankTypeScale.body,
                            color = yankColors.danger,
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        if (ClipboardCapture.copyPlainText(context, repository, tokenToDisplay, sensitive = true)) {
                            sendKeyCopyError = null
                            sendKeyCopyNonce += 1
                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        } else {
                            sendKeyCopyError = "Could not copy send key."
                            performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                        }
                    },
                ) {
                    Text(if (sendKeyCopied) "Copied" else "Copy")
                }
            },
            dismissButton = {
                TextButton(onClick = { createdTokenValue = null }) {
                    Text("Close")
                }
            },
        )
    }

    val pendingRevoke = tokenToRevoke
    if (pendingRevoke != null) {
        AlertDialog(
            onDismissRequest = { tokenToRevoke = null },
            title = { Text("Revoke ${pendingRevoke.name}?") },
            text = {
                Text("${pendingRevoke.name} will stop being able to send clips to your inbox.")
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val targetId = pendingRevoke.id
                        tokenToRevoke = null
                        scope.launch {
                            try {
                                syncEngine.deleteInboxToken(targetId)
                                inboxTokens = syncEngine.listInboxTokens()
                                inboxError = null
                                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SYNC_SCREEN_TAG, "Failed to revoke inbox token: ${error.message}", error)
                                inboxError = error.message ?: "Could not revoke token"
                            }
                        }
                    },
                ) {
                    Text("Revoke", color = yankColors.danger)
                }
            },
            dismissButton = {
                TextButton(onClick = { tokenToRevoke = null }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showDisconnectConfirm) {
        AlertDialog(
            onDismissRequest = { showDisconnectConfirm = false },
            title = { Text("Disconnect this phone?") },
            text = {
                Text(
                    "This phone stops syncing with ${syncState.serverAddress}. " +
                        "Clips already on this phone stay here; synced snippets are removed from this phone.",
                )
            },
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
        verticalArrangement = Arrangement.spacedBy(YankSpace.xs),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = "Headers",
                fontSize = YankTypeScale.body,
                fontWeight = FontWeight.SemiBold,
                color = yankColors.secondaryInk,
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
            fontSize = YankTypeScale.body,
            color = yankColors.secondaryInk,
        )
        removeError?.let {
            Text(text = it, fontSize = YankTypeScale.body, color = yankColors.danger)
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
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.md)) {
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
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Password,
                        autoCorrectEnabled = false,
                    ),
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { password() },
                )
                if (errorText != null) {
                    Text(
                        text = errorText.orEmpty(),
                        color = yankColors.danger,
                        fontSize = YankTypeScale.body,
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
    onCopy: () -> Boolean,
    onConfirmed: () -> Unit,
) {
    val yankColors = LocalYankColors.current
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
                val progress = (elapsed.toFloat() / HOLD_CONFIRM_DURATION_MS.toFloat()).coerceIn(0f, 1f)
                holdProgress = progress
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
        title = { Text("Recovery key") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(YankSpace.lg),
            ) {
                Text(
                    text = "Save this key now — it is shown once. Anyone with it can read your synced clips.",
                    fontSize = YankTypeScale.input,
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
                        fontSize = YankTypeScale.input,
                        lineHeight = YankTypeScale.stat,
                        modifier = Modifier.padding(YankSpace.xl),
                    )
                }
                OutlinedButton(
                    onClick = {
                        if (onCopy()) {
                            copyFailed = false
                            copyNonce += 1
                        } else {
                            copyFailed = true
                        }
                    },
                    shape = RoundedCornerShape(YankRadius.md),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = YankControlTarget.touch),
                ) {
                    Icon(
                        imageVector = if (copied) Icons.Outlined.Check else Icons.Outlined.ContentCopy,
                        contentDescription = null,
                        modifier = Modifier.size(16.dp),
                    )
                    Spacer(modifier = Modifier.size(YankSpace.md))
                    Text(if (copied) "Copied" else "Copy")
                }
                if (copyFailed) {
                    Text(
                        text = "Could not copy recovery key.",
                        fontSize = YankTypeScale.body,
                        color = yankColors.danger,
                    )
                }
            }
        },
        confirmButton = {
            val holdBg = if (reduceMotion && holding) {
                yankColors.accentFill
            } else {
                MaterialTheme.colorScheme.surfaceContainerHighest
            }
            val holdTextColor = if ((reduceMotion && holding) || (!reduceMotion && holdProgress > 0.5f)) {
                yankColors.onAccentFill
            } else {
                MaterialTheme.colorScheme.onSurface
            }
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(IntrinsicSize.Min)
                    .heightIn(min = YankControlTarget.touch)
                    .clip(RoundedCornerShape(YankRadius.md))
                    .background(holdBg)
                    .semantics(mergeDescendants = true) {
                        role = Role.Button
                        contentDescription = "Hold — I saved it"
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
                            .background(yankColors.accentFill),
                    )
                }
                Text(
                    text = "Hold — I saved it",
                    fontWeight = FontWeight.SemiBold,
                    color = holdTextColor,
                    modifier = Modifier.padding(horizontal = YankSpace.xl, vertical = YankSpace.md),
                )
            }
        },
    )
}

private fun extractPastedRecoveryNote(raw: String): Pair<String, String>? {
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

private fun formatCountdown(seconds: Long): String {
    val clamped = seconds.coerceAtLeast(0L)
    val mins = clamped / 60L
    val secs = clamped % 60L
    return String.format(Locale.US, "%d:%02d", mins, secs)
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
