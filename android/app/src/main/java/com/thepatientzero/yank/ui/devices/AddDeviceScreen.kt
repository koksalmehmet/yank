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
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.PairingApprovalResult
import com.thepatientzero.yank.sync.PairingExpiredException
import com.thepatientzero.yank.sync.PairingOffer
import com.thepatientzero.yank.sync.PairingRequestState
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.net.SocketTimeoutException

private const val ADD_DEVICE_TAG = "YankAddDevice"
private const val TOAST_DURATION_MS = 1500L
private const val COUNTDOWN_TICK_MS = 1000L
private const val PAIRING_POLL_MS = 1500L
private const val QR_SIZE_PX = 480
private val QR_SIZE = 220.dp
private val QR_PADDING = 12.dp
private val CONFIRM_TOP = 120.dp
private val CONFIRM_CODE_SIZE = 28.sp
private const val CONFIRM_CODE_SPACING = 0.16f
private val FORM_TOP_BAR_HEIGHT = 52.dp
private val BUTTON_HEIGHT = 48.dp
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
        Text(text = title, fontSize = YankType.body, fontWeight = FontWeight.SemiBold)
        IconButton(onClick = onClose) {
            Icon(Icons.Outlined.Close, contentDescription = "Close")
        }
    }
}

/** The big amber button at the bottom of a form; [label] is the board's word. */
@Composable
internal fun PrimaryButton(label: String, enabled: Boolean, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val colors = LocalYankColors.current
    Button(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(YankRadius.group),
        colors = ButtonDefaults.buttonColors(containerColor = colors.accent, contentColor = colors.accentInk),
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = BUTTON_HEIGHT),
    ) {
        Text(text = label, fontSize = YankType.body, fontWeight = FontWeight.SemiBold)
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
            .background(MaterialTheme.colorScheme.surface),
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
                .padding(bottom = BOTTOM_BUTTON_GAP + BUTTON_HEIGHT + YankSpace.s4),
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
    var status by remember { mutableStateOf<String?>(null) }
    var waitingForDevice by remember { mutableStateOf(false) }
    var expired by remember { mutableStateOf(false) }
    var nowEpochSec by remember { mutableLongStateOf(System.currentTimeMillis() / 1000L) }

    fun requestOffer() {
        if (starting) return
        starting = true
        scope.launch {
            runCatching { syncEngine.startPairingOffer() }
                .onSuccess { offer ->
                    activeOffer = offer
                    nowEpochSec = System.currentTimeMillis() / 1000L
                    confirmationInput = ""
                    status = null
                    waitingForDevice = false
                    expired = false
                }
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
        while (isActive) {
            if (System.currentTimeMillis() / 1000L >= offer.expiresAt) {
                expired = true
                waitingForDevice = false
                syncEngine.cancelPairingOffer()
                break
            }
            delay(PAIRING_POLL_MS)
            if (!waitingForDevice) continue
            try {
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

    Column(
        modifier = Modifier
            .fillMaxSize()
            .imePadding(),
    ) {
        FormTopBar(title = "Add device", onClose = { closeAndCancel() })

        val offer = activeOffer
        Column(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = YankSpace.s5, vertical = YankSpace.s4),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
        ) {
            if (offer != null) {
                val link = remember(offer) { pairingLink(offer.serverAddress, offer.pairingCode) }
                val qr = remember(link) { QrCodeBitmap.generate(link, QR_SIZE_PX).asImageBitmap() }
                val remaining = (offer.expiresAt - nowEpochSec).coerceAtLeast(0L)
                val isExpired = expired || remaining == 0L

                Image(
                    bitmap = qr,
                    contentDescription = "Code to scan on the other device",
                    modifier = Modifier
                        .size(QR_SIZE)
                        .clip(RoundedCornerShape(YankRadius.group))
                        .background(Color.White)
                        .padding(QR_PADDING),
                )
                Text(
                    text = "Scan it with Yank on the other device, or open the link there.",
                    fontSize = YankType.body,
                    color = colors.text2,
                    textAlign = TextAlign.Center,
                )
                TextButton(
                    onClick = {
                        val copied = ClipboardCapture.copyPlainText(context, repository, link, sensitive = true)
                        performYankHaptic(view, if (copied) YankHaptic.CONFIRM else YankHaptic.REJECT)
                        if (!copied) onFailure("Could not copy the link")
                    },
                    modifier = Modifier.heightIn(min = YankControlTarget.touch),
                ) {
                    Text(text = "Copy link", color = colors.accentText, fontSize = YankType.body)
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
                if (!isExpired) {
                    YankField(
                        label = "Confirmation code",
                        value = confirmationInput,
                        onValueChange = { confirmationInput = it },
                        enabled = !waitingForDevice,
                    )
                }
                status?.let { Text(text = it, fontSize = YankType.meta, color = colors.text2, textAlign = TextAlign.Center) }
            }
        }

        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(start = YankSpace.s4, end = YankSpace.s4, bottom = YankSpace.s5),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
        ) {
            val offerNow = activeOffer
            val isExpired = expired || (offerNow != null && offerNow.expiresAt <= nowEpochSec)
            if (offerNow == null || isExpired) {
                PrimaryButton(
                    label = if (starting) "Starting…" else "New code",
                    enabled = !starting,
                    onClick = { requestOffer() },
                )
            } else {
                PrimaryButton(
                    label = "Add device",
                    enabled = confirmationInput.isNotBlank() && !waitingForDevice,
                    onClick = {
                        scope.launch {
                            runCatching { syncEngine.approvePairingOffer(offerNow, confirmationInput) }
                                .onSuccess { result ->
                                    when (result) {
                                        is PairingApprovalResult.Paired -> {
                                            activeOffer = null
                                            waitingForDevice = false
                                            onPaired()
                                        }
                                        PairingApprovalResult.WaitingForDevice -> waitingForDevice = true
                                        PairingApprovalResult.NoMatchingRequest ->
                                            status = "No matching request yet. Try again."
                                    }
                                }
                                .onFailure { error ->
                                    if (error is PairingExpiredException) {
                                        expired = true
                                        waitingForDevice = false
                                    }
                                    status = error.message ?: "Could not add the device"
                                }
                        }
                    },
                )
            }
            TextButton(
                onClick = { closeAndCancel() },
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = BUTTON_HEIGHT),
            ) {
                Text(text = "Cancel", color = MaterialTheme.colorScheme.onSurface, fontSize = YankType.body)
            }
        }
    }
}

@Composable
private fun JoinDevice(
    syncEngine: SyncEngine,
    onClose: () -> Unit,
    onFailure: (String) -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var joinToken by remember { mutableIntStateOf(0) }
    var joinJob by remember { mutableStateOf<Job?>(null) }
    var pollJob by remember { mutableStateOf<Job?>(null) }
    var pendingRequest by remember { mutableStateOf<PairingRequestState?>(null) }
    var joining by remember { mutableStateOf(false) }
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
        joining = false
    }

    fun failJoin(token: Int, message: String) {
        if (token != joinToken) return
        pendingRequest = null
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
                    if (syncEngine.pollPairingJoin(request, generation)) {
                        if (token == joinToken) pendingRequest = null
                        break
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

    fun pasteLink() {
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = manager?.primaryClip
        val text = if (clip != null && clip.itemCount > 0) {
            clip.getItemAt(0).coerceToText(context)?.toString()?.trim()
        } else {
            null
        }
        val parsed = text?.let { parsePairingQrPayload(it) }
        if (parsed == null) {
            performYankHaptic(view, YankHaptic.REJECT)
            onFailure("That is not a Yank link")
            return
        }
        performYankHaptic(view, YankHaptic.CONFIRM)
        submitJoin(parsed.serverAddress, parsed.pairingCode)
    }

    val request = pendingRequest
    if (request == null && !joining) {
        QrScannerScreen(
            onScanned = { scanned ->
                performYankHaptic(view, YankHaptic.CONFIRM)
                submitJoin(scanned.serverAddress, scanned.pairingCode)
            },
            onPasteLink = { pasteLink() },
            onClose = onClose,
        )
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
                Text(text = "Joining…", fontSize = YankType.title, fontWeight = FontWeight.SemiBold)
            } else {
                val remaining = (request.expiresAt - nowEpochSec).coerceAtLeast(0L)
                Text(text = "Confirm on your other device", fontSize = YankType.title, fontWeight = FontWeight.SemiBold)
                Spacer(modifier = Modifier.height(YankSpace.s2))
                Text(
                    text = "It shows the same code.",
                    fontSize = YankType.body,
                    color = colors.text2,
                    textAlign = TextAlign.Center,
                )
                Spacer(modifier = Modifier.height(YankSpace.s6))
                Text(
                    text = request.confirmationSpaced,
                    fontSize = CONFIRM_CODE_SIZE,
                    fontWeight = FontWeight.SemiBold,
                    fontFamily = FontFamily.Monospace,
                    letterSpacing = CONFIRM_CODE_SPACING.em,
                    textAlign = TextAlign.Center,
                )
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
