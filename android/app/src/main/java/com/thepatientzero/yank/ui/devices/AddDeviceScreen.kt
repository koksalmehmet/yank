// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import android.content.ClipboardManager
import android.content.Context
import android.util.Log
import androidx.compose.foundation.Image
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
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.PairingApprovalResult
import com.thepatientzero.yank.sync.PairingCandidate
import com.thepatientzero.yank.sync.PairingExpiredException
import com.thepatientzero.yank.sync.PairingJoinProgress
import com.thepatientzero.yank.sync.PairingOffer
import com.thepatientzero.yank.sync.PairingRequestState
import com.thepatientzero.yank.sync.SyncCrypto
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncInviteLink
import com.thepatientzero.yank.sync.SyncLink
import com.thepatientzero.yank.sync.SyncLinks
import com.thepatientzero.yank.sync.SyncNetworkProvider
import com.thepatientzero.yank.sync.SyncPairingLink
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import java.net.SocketTimeoutException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private const val ADD_DEVICE_TAG = "YankAddDevice"
private const val TOAST_DURATION_MS = 1500L
private const val COUNTDOWN_TICK_MS = 1000L
private const val PAIRING_POLL_MS = 1500L
private const val QR_SIZE_PX = 480
private val QR_SIZE = 220.dp
private val QR_PADDING = 12.dp
private val CONFIRM_TOP = 120.dp
private const val CONFIRM_CODE_SPACING = 0.16f
private val FORM_TOP_BAR_HEIGHT = 52.dp
private val BOTTOM_BUTTON_GAP = 48.dp

/** A close button and title in the 52 dp bar the Add device boards share. */
@Composable
internal fun FormTopBar(title: String, onClose: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .statusBarsPadding()
            .height(FORM_TOP_BAR_HEIGHT)
            .padding(start = YankSpace.s4, end = YankSpace.s2),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(text = title, style = MaterialTheme.typography.titleMedium)
        IconButton(onClick = onClose) {
            Icon(Icons.Outlined.Close, contentDescription = "Close")
        }
    }
}

@Composable
internal fun PrimaryButton(label: String, enabled: Boolean, onClick: () -> Unit, modifier: Modifier = Modifier) {
    YankButton(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.fillMaxWidth(),
    ) {
        Text(text = label, fontSize = YankType.body, fontWeight = FontWeight.Bold)
    }
}

/**
 * Add device. On a connected phone it shows this phone's code for another device; on a phone without
 * an account it scans the other device's code and shows the number to confirm there.
 */
@Composable
fun AddDeviceScreen(
    syncState: SyncUiState,
    syncEngine: SyncEngine,
    repository: ClipRepository,
    onClose: () -> Unit,
) {
    val startedConnected = remember { syncState.connected }
    val view = LocalView.current

    var toastVisible by remember { mutableStateOf(false) }
    var toastLabel by remember { mutableStateOf("") }
    var toastIsError by remember { mutableStateOf(false) }
    var toastNonce by remember { mutableIntStateOf(0) }
    var finished by remember { mutableStateOf(false) }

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
            if (finished) onClose()
        }
    }

    fun deviceAdded() {
        performYankHaptic(view, YankHaptic.CONFIRM)
        finished = true
        showToast("Device added")
    }

    LaunchedEffect(syncState.connected) {
        if (!startedConnected && syncState.connected && !finished) deviceAdded()
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.background),
    ) {
        if (startedConnected) {
            OfferDevice(
                syncEngine = syncEngine,
                repository = repository,
                onPaired = { deviceAdded() },
                onClose = onClose,
                onFailure = { showToast(it, isError = true) },
            )
        } else {
            JoinDevice(
                syncEngine = syncEngine,
                onClose = onClose,
                onFailure = { showToast(it, isError = true) },
            )
        }

        YankToast(
            visible = toastVisible,
            label = toastLabel,
            nonce = toastNonce,
            isError = toastIsError,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(bottom = BOTTOM_BUTTON_GAP + YankControlTarget.touch + YankSpace.s4),
        )
    }
}

@Composable
private fun OfferDevice(
    syncEngine: SyncEngine,
    repository: ClipRepository,
    onPaired: () -> Unit,
    onClose: () -> Unit,
    onFailure: (String) -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var activeOffer by remember { mutableStateOf<PairingOffer?>(null) }
    var starting by remember { mutableStateOf(false) }
    var confirmationInput by remember { mutableStateOf("") }
    var candidates by remember { mutableStateOf<List<PairingCandidate>>(emptyList()) }
    var chosen by remember { mutableStateOf<PairingCandidate?>(null) }
    var checkDigits by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<String?>(null) }
    var waitingForDevice by remember { mutableStateOf(false) }
    var expired by remember { mutableStateOf(false) }
    var scanning by remember { mutableStateOf(false) }
    var nowEpochSec by remember { mutableLongStateOf(System.currentTimeMillis() / 1000L) }

    fun showOffer(offer: PairingOffer) {
        activeOffer = offer
        nowEpochSec = System.currentTimeMillis() / 1000L
        confirmationInput = ""
        candidates = emptyList()
        chosen = null
        checkDigits = null
        status = null
        waitingForDevice = false
        expired = false
    }

    fun requestOffer() {
        if (starting) return
        starting = true
        scope.launch {
            runCatching { syncEngine.startPairingOffer() }
                .onSuccess { offer -> showOffer(offer) }
                .onFailure { error ->
                    Log.w(ADD_DEVICE_TAG, "Could not start pairing: ${error.message}", error)
                    onFailure(error.message ?: "Could not start pairing")
                }
            starting = false
        }
    }

    fun closeAndCancel() {
        scope.launch {
            syncEngine.cancelPairingOffer()
            onClose()
        }
    }

    fun applyApproval(result: PairingApprovalResult) {
        when (result) {
            is PairingApprovalResult.Paired -> {
                activeOffer = null
                waitingForDevice = false
                onPaired()
            }
            PairingApprovalResult.WaitingForDevice -> waitingForDevice = true
            PairingApprovalResult.NoMatchingRequest -> status = "No matching request yet. Try again."
        }
    }

    fun applyApprovalFailure(error: Throwable) {
        if (error is PairingExpiredException) {
            expired = true
            waitingForDevice = false
        }
        status = error.message ?: "Could not add the device"
    }

    fun useScannedLink(link: SyncLink) {
        scanning = false
        if (link !is SyncPairingLink || !link.shownByNewDevice) {
            performYankHaptic(view, YankHaptic.REJECT)
            onFailure("That code is not from a new device")
            return
        }
        performYankHaptic(view, YankHaptic.CONFIRM)
        scope.launch {
            runCatching { syncEngine.startScannedPairing(link) }
                .onSuccess { offer -> showOffer(offer) }
                .onFailure { error ->
                    Log.w(ADD_DEVICE_TAG, "Could not use the scanned code: ${error.message}", error)
                    onFailure(error.message ?: "Could not use that code")
                }
        }
    }

    fun pasteScannedLink() {
        val link = readClipboardLink(context)
        if (link == null) {
            performYankHaptic(view, YankHaptic.REJECT)
            onFailure("That is not a Yank link")
            return
        }
        useScannedLink(link)
    }

    suspend fun pick(offer: PairingOffer, candidate: PairingCandidate) {
        checkDigits = syncEngine.showPairingCheck(offer, candidate.id)
        chosen = candidate
    }

    LaunchedEffect(Unit) { requestOffer() }

    LaunchedEffect(activeOffer) {
        if (activeOffer == null) return@LaunchedEffect
        while (isActive) {
            nowEpochSec = System.currentTimeMillis() / 1000L
            delay(COUNTDOWN_TICK_MS)
        }
    }

    LaunchedEffect(activeOffer, waitingForDevice) {
        val offer = activeOffer ?: return@LaunchedEffect
        val pairing2 = SyncCrypto.isPairing2(offer.capability)
        while (isActive) {
            if (System.currentTimeMillis() / 1000L >= offer.expiresAt) {
                expired = true
                waitingForDevice = false
                syncEngine.cancelPairingOffer()
                break
            }
            delay(PAIRING_POLL_MS)
            val lookingForDevice = pairing2 && !waitingForDevice && chosen == null
            if (!waitingForDevice && !lookingForDevice) continue
            try {
                if (lookingForDevice) {
                    val found = syncEngine.pollPairingCandidates(offer)
                    candidates = found
                    found.singleOrNull()?.let { pick(offer, it) }
                } else {
                    when (syncEngine.pollPairingOfferCompletion(offer)) {
                        is PairingApprovalResult.Paired -> {
                            waitingForDevice = false
                            activeOffer = null
                            onPaired()
                            break
                        }
                        PairingApprovalResult.WaitingForDevice -> Unit
                        PairingApprovalResult.NoMatchingRequest -> Unit
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (timedOut: PairingExpiredException) {
                expired = true
                waitingForDevice = false
                status = timedOut.message
                break
            } catch (timeout: SocketTimeoutException) {
                Log.w(ADD_DEVICE_TAG, "Pairing poll timed out, retrying: ${timeout.message}")
            } catch (error: Exception) {
                Log.w(ADD_DEVICE_TAG, "Pairing poll failed: ${error.message}", error)
                status = error.message ?: "Could not check the other device yet"
            }
        }
    }

    if (scanning) {
        QrScannerScreen(
            onScanned = { useScannedLink(it) },
            onPasteLink = { pasteScannedLink() },
            onClose = { scanning = false },
        )
        return
    }

    val offer = activeOffer
    val pairing2 = offer != null && SyncCrypto.isPairing2(offer.capability)
    val scannedOffer = offer != null && SyncCrypto.isScannedCode(offer.capability)
    val isExpired = expired || (offer != null && offer.expiresAt <= nowEpochSec)
    val picked = chosen

    Column(
        modifier = Modifier
            .fillMaxSize()
            .imePadding(),
    ) {
        FormTopBar(title = "Add device", onClose = { closeAndCancel() })

        Column(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = YankSpace.s5, vertical = YankSpace.s4),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
        ) {
            if (offer != null && picked != null && !isExpired) {
                Spacer(modifier = Modifier.height(CONFIRM_TOP))
                Text(text = "Add “${picked.name}”?", style = MaterialTheme.typography.titleLarge)
                Text(
                    text = "Check that it shows the same number.",
                    fontSize = YankType.body,
                    color = colors.text2,
                    textAlign = TextAlign.Center,
                )
                checkDigits?.let { CheckDigits(formatCheckDigits(it)) }
                if (waitingForDevice) {
                    Text(
                        text = "Approved. Waiting for the other device…",
                        fontSize = YankType.meta,
                        color = colors.text2,
                        textAlign = TextAlign.Center,
                    )
                }
            } else if (offer != null) {
                val remaining = (offer.expiresAt - nowEpochSec).coerceAtLeast(0L)
                if (!scannedOffer) {
                    val link = remember(offer) { SyncLinks.pairingLink(offer.serverAddress, offer.pairingCode) }
                    val qr = remember(link) { QrCodeBitmap.generate(link, QR_SIZE_PX).asImageBitmap() }

                    Image(
                        bitmap = qr,
                        contentDescription = "Code to scan on the other device",
                        modifier = Modifier
                            .size(QR_SIZE)
                            .clip(RoundedCornerShape(YankRadius.card))
                            .background(Color.White)
                            .padding(QR_PADDING),
                    )
                    Text(
                        text = "Scan it with Yank on the other device, or open the link there.",
                        fontSize = YankType.body,
                        color = colors.text2,
                        textAlign = TextAlign.Center,
                    )
                    YankSecondaryButton(
                        onClick = {
                            val copied = ClipboardCapture.copyPlainText(context, repository, link, sensitive = true)
                            performYankHaptic(view, if (copied) YankHaptic.CONFIRM else YankHaptic.REJECT)
                            if (!copied) onFailure("Could not copy the link")
                        },
                        modifier = Modifier.heightIn(min = YankControlTarget.touch),
                    ) {
                        Text(text = "Copy link", color = colors.text, fontSize = YankType.body)
                    }
                }
                Text(
                    text = when {
                        isExpired -> "Expired"
                        waitingForDevice -> "Approved. Waiting for the other device…"
                        else -> "Waiting for the other device · expires in ${formatCountdown(remaining)}"
                    },
                    fontSize = YankType.meta,
                    color = if (isExpired) colors.bad else colors.text2,
                    textAlign = TextAlign.Center,
                )
                if (pairing2 && !isExpired && candidates.size > 1) {
                    GroupTitle("More than one device is asking")
                    GroupCard {
                        candidates.forEachIndexed { index, candidate ->
                            GroupRow(
                                title = candidate.name,
                                value = formatPlatformLabel(candidate.platform),
                                divider = index < candidates.lastIndex,
                                onClick = {
                                    scope.launch {
                                        runCatching { pick(offer, candidate) }
                                            .onFailure { error -> status = error.message ?: "Could not check that device" }
                                    }
                                },
                            )
                        }
                    }
                }
                if (!pairing2 && !isExpired) {
                    YankField(
                        label = "Confirmation code",
                        value = confirmationInput,
                        onValueChange = { confirmationInput = it },
                        enabled = !waitingForDevice,
                    )
                }
            }
            status?.let { Text(text = it, fontSize = YankType.meta, color = colors.text2, textAlign = TextAlign.Center) }
        }

        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(start = YankSpace.s4, end = YankSpace.s4, bottom = YankSpace.s5),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
        ) {
            when {
                offer == null || isExpired -> PrimaryButton(
                    label = if (starting) "Starting…" else "New code",
                    enabled = !starting,
                    onClick = { requestOffer() },
                )
                pairing2 && picked == null -> YankSecondaryButton(
                    onClick = { scanning = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(text = "Scan a code", color = colors.text, fontSize = YankType.body)
                }
                else -> PrimaryButton(
                    label = "Add device",
                    enabled = (picked != null || confirmationInput.isNotBlank()) && !waitingForDevice,
                    onClick = {
                        scope.launch {
                            runCatching {
                                if (picked != null) {
                                    syncEngine.approvePairingCandidate(offer, picked.id)
                                } else {
                                    syncEngine.approvePairingOffer(offer, confirmationInput)
                                }
                            }
                                .onSuccess { result -> applyApproval(result) }
                                .onFailure { error -> applyApprovalFailure(error) }
                        }
                    },
                )
            }
            YankSecondaryButton(
                onClick = { closeAndCancel() },
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    text = if (picked != null && !waitingForDevice) "Don’t add" else "Cancel",
                    color = MaterialTheme.colorScheme.onSurface,
                    fontSize = YankType.body,
                )
            }
        }
    }
}

/** The Yank link on the clipboard, or null when it holds none. */
private fun readClipboardLink(context: Context): SyncLink? {
    val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
    val clip = manager?.primaryClip
    val text = if (clip != null && clip.itemCount > 0) clip.getItemAt(0).coerceToText(context)?.toString()?.trim() else null
    return text?.let { SyncLinks.parse(it) }
}

/** The digits both devices show during pairing 2, or the typed code of the older flow. */
@Composable
private fun CheckDigits(text: String) {
    Text(
        text = text,
        fontSize = YankType.display,
        fontWeight = FontWeight.Bold,
        fontFamily = FontFamily.Monospace,
        letterSpacing = CONFIRM_CODE_SPACING.em,
        textAlign = TextAlign.Center,
    )
}

private const val CHECK_GROUP_SIZE = 3

/** Six digits as the boards write them: "482 913". */
private fun formatCheckDigits(digits: String): String = "${digits.take(CHECK_GROUP_SIZE)} ${digits.drop(CHECK_GROUP_SIZE)}"

@Composable
private fun JoinDevice(
    syncEngine: SyncEngine,
    onClose: () -> Unit,
    onFailure: (String) -> Unit,
) {
    val context = LocalContext.current
    val uriHandler = LocalUriHandler.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var joinToken by remember { mutableIntStateOf(0) }
    var joinJob by remember { mutableStateOf<Job?>(null) }
    var pollJob by remember { mutableStateOf<Job?>(null) }
    var pendingRequest by remember { mutableStateOf<PairingRequestState?>(null) }
    var checkDigits by remember { mutableStateOf<String?>(null) }
    var joining by remember { mutableStateOf(false) }
    var selectedLink by remember { mutableStateOf<SyncLink?>(null) }
    var provider by remember { mutableStateOf(SyncNetworkProvider.Direct) }
    var nowEpochSec by remember { mutableLongStateOf(System.currentTimeMillis() / 1000L) }

    DisposableEffect(syncEngine) {
        onDispose { syncEngine.cancelPairingJoin() }
    }

    LaunchedEffect(pendingRequest) {
        if (pendingRequest == null) return@LaunchedEffect
        while (isActive) {
            nowEpochSec = System.currentTimeMillis() / 1000L
            delay(COUNTDOWN_TICK_MS)
        }
    }

    fun abandonJoin() {
        joinToken += 1
        syncEngine.cancelPairingJoin()
        joinJob?.cancel()
        joinJob = null
        pollJob?.cancel()
        pollJob = null
        pendingRequest = null
        checkDigits = null
        joining = false
    }

    fun failJoin(token: Int, message: String) {
        if (token != joinToken) return
        pendingRequest = null
        checkDigits = null
        joining = false
        onFailure(message)
    }

    fun startPoll(request: PairingRequestState, token: Int, generation: Long) {
        pollJob?.cancel()
        pollJob = scope.launch {
            while (isActive && token == joinToken) {
                if (System.currentTimeMillis() / 1000L >= request.expiresAt) {
                    failJoin(token, "That code expired. Ask for a new one.")
                    break
                }
                delay(PAIRING_POLL_MS)
                if (!isActive || token != joinToken) break
                try {
                    when (val progress = syncEngine.pollPairingJoin(request, generation)) {
                        PairingJoinProgress.Joined -> {
                            if (token == joinToken) pendingRequest = null
                            break
                        }
                        is PairingJoinProgress.Check -> if (token == joinToken) checkDigits = progress.digits
                        PairingJoinProgress.Waiting -> Unit
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (expired: PairingExpiredException) {
                    failJoin(token, expired.message ?: "That code expired. Ask for a new one.")
                    break
                } catch (timeout: SocketTimeoutException) {
                    Log.w(ADD_DEVICE_TAG, "Pairing poll timed out, retrying: ${timeout.message}")
                } catch (error: Exception) {
                    Log.w(ADD_DEVICE_TAG, "Pairing failed: ${error.message}", error)
                    failJoin(token, error.message ?: "Pairing failed")
                    break
                }
            }
        }
    }

    fun submitJoin(targetAddress: String, targetCode: String) {
        if (joining) return
        val token = joinToken + 1
        val generation = syncEngine.beginPairingJoin()
        joinToken = token
        joinJob?.cancel()
        pollJob?.cancel()
        pendingRequest = null
        joining = true
        joinJob = scope.launch {
            try {
                syncEngine.connectNetwork(targetAddress, provider, uriHandler::openUri)
                val request = syncEngine.startPairingJoin(targetAddress, targetCode)
                if (!isActive || token != joinToken) return@launch
                pendingRequest = request
                nowEpochSec = System.currentTimeMillis() / 1000L
                joining = false
                startPoll(request, token, generation)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(ADD_DEVICE_TAG, "Could not start pairing: ${error.message}", error)
                failJoin(token, error.message ?: "Could not use that code")
            }
        }
    }

    fun submitInvite(invite: SyncInviteLink) {
        if (joining) return
        val token = joinToken + 1
        joinToken = token
        joinJob?.cancel()
        joining = true
        joinJob = scope.launch {
            try {
                syncEngine.connectNetwork(invite.serverAddress, provider, uriHandler::openUri)
                syncEngine.createAccountFromInvite(invite)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(ADD_DEVICE_TAG, "Could not use the invite: ${error.message}", error)
                failJoin(token, error.message ?: "Could not connect")
            }
        }
    }

    fun openLink(link: SyncLink) {
        performYankHaptic(view, YankHaptic.CONFIRM)
        provider = syncEngine.networkProvider(link.serverAddress)
        selectedLink = link
    }

    fun pasteLink() {
        val parsed = readClipboardLink(context)
        if (parsed == null) {
            performYankHaptic(view, YankHaptic.REJECT)
            onFailure("That is not a Yank link")
            return
        }
        openLink(parsed)
    }

    val request = pendingRequest
    val link = selectedLink
    if (request == null && !joining) {
        if (link == null) {
            QrScannerScreen(
                onScanned = { openLink(it) },
                onPasteLink = { pasteLink() },
                onClose = onClose,
            )
        } else {
            Column(Modifier.fillMaxSize()) {
                FormTopBar(title = "Add device", onClose = { selectedLink = null })
                Column(
                    modifier = Modifier.weight(1f).verticalScroll(rememberScrollState())
                        .padding(horizontal = YankSpace.s4, vertical = YankSpace.s5),
                ) {
                    Text(
                        text = link.serverAddress,
                        fontSize = YankType.body,
                        modifier = Modifier.padding(horizontal = YankSpace.s4),
                    )
                    Spacer(Modifier.height(YankSpace.s3))
                    NetworkProviderPicker(provider) { provider = it }
                }
                PrimaryButton(
                    label = "Connect",
                    enabled = true,
                    onClick = {
                        when (link) {
                            is SyncPairingLink -> submitJoin(link.serverAddress, link.pairingCode)
                            is SyncInviteLink -> submitInvite(link)
                        }
                    },
                    modifier = Modifier.navigationBarsPadding()
                        .padding(start = YankSpace.s4, end = YankSpace.s4, bottom = YankSpace.s5),
                )
            }
        }
        return
    }

    Column(modifier = Modifier.fillMaxSize()) {
        FormTopBar(title = "Add device", onClose = { abandonJoin(); onClose() })
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = YankSpace.s5, end = YankSpace.s5, top = CONFIRM_TOP),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            if (request == null) {
                Text(text = "Joining…", style = MaterialTheme.typography.titleLarge)
            } else {
                val remaining = (request.expiresAt - nowEpochSec).coerceAtLeast(0L)
                val digits = checkDigits
                val typedCode = request.confirmationSpaced
                if (digits == null && typedCode.isEmpty()) {
                    Text(text = "Waiting for the other device", style = MaterialTheme.typography.titleLarge)
                } else {
                    Text(text = "Confirm on your other device", style = MaterialTheme.typography.titleLarge)
                    Spacer(modifier = Modifier.height(YankSpace.s2))
                    Text(
                        text = if (digits != null) "It shows the same number." else "It shows the same code.",
                        fontSize = YankType.body,
                        color = colors.text2,
                        textAlign = TextAlign.Center,
                    )
                    Spacer(modifier = Modifier.height(YankSpace.s6))
                    CheckDigits(if (digits != null) formatCheckDigits(digits) else typedCode)
                }
                Spacer(modifier = Modifier.height(YankSpace.s4))
                Text(
                    text = "Waiting · expires in ${formatCountdown(remaining)}",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
            }
        }
    }
}
