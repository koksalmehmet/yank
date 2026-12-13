// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncInviteLink
import com.thepatientzero.yank.sync.SyncLinks
import com.thepatientzero.yank.sync.SyncNetworkProvider
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.YankChoiceRow
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private const val SERVER_HINT = "sync.example.org"
private const val INVITE_HINT = "https://sync.example.org/invite#…"

/** Use recovery key: the server and the key, then Continue. */
@Composable
fun RecoveryKeyScreen(
    syncEngine: SyncEngine,
    onClose: () -> Unit,
    onDone: () -> Unit,
) {
    val view = LocalView.current
    val uriHandler = LocalUriHandler.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var server by remember { mutableStateOf("") }
    var key by remember { mutableStateOf("") }
    var providerChoice by remember { mutableStateOf<SyncNetworkProvider?>(null) }
    val savedProvider = remember(server) {
        try {
            syncEngine.networkProvider(syncEngine.parseAddress(server).canonical)
        } catch (_: IllegalArgumentException) {
            SyncNetworkProvider.Direct
        }
    }
    val provider = providerChoice ?: savedProvider
    var showKey by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.background)
            .imePadding(),
    ) {
        FormTopBar(title = "Use recovery key", onClose = onClose)
        Column(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = YankSpace.s4, vertical = YankSpace.s5),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
        ) {
            YankField(
                label = "Server",
                value = server,
                enabled = !busy,
                onValueChange = {
                    server = it
                    errorText = null
                },
                placeholder = SERVER_HINT,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false),
            )
            YankField(
                label = "Recovery key",
                value = key,
                enabled = !busy,
                onValueChange = { next ->
                    val note = extractPastedRecoveryNote(next)
                    if (note != null) {
                        server = note.first
                        key = note.second
                    } else {
                        key = next.replace('\n', ' ')
                    }
                    errorText = null
                },
                secret = !showKey,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                trailingIcon = {
                    IconButton(onClick = { showKey = !showKey }) {
                        Icon(
                            imageVector = if (showKey) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility,
                            contentDescription = if (showKey) "Hide recovery key" else "Show recovery key",
                        )
                    }
                },
            )
            NetworkProviderPicker(syncEngine, provider, enabled = !busy) {
                providerChoice = it
                errorText = null
            }
            errorText?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
        }
        PrimaryButton(
            label = if (busy) "Connecting…" else "Continue",
            enabled = !busy && server.isNotBlank() && key.isNotBlank(),
            onClick = {
                val address = server
                val recoveryKey = key
                busy = true
                errorText = null
                scope.launch {
                    try {
                        syncEngine.connectNetwork(address, provider, uriHandler::openUri)
                        syncEngine.recoverAccount(address, recoveryKey)
                        performYankHaptic(view, YankHaptic.CONFIRM)
                        onDone()
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        errorText = error.message ?: "Could not use that key"
                        performYankHaptic(view, YankHaptic.REJECT)
                    } finally {
                        busy = false
                    }
                }
            },
            modifier = Modifier
                .navigationBarsPadding()
                .padding(start = YankSpace.s4, end = YankSpace.s4, bottom = YankSpace.s5),
        )
    }
}

/** Connect to your Yank server from an invite or through Cloudflare sign-in. */
@Composable
fun ConnectServerScreen(
    syncEngine: SyncEngine,
    onClose: () -> Unit,
    onDone: () -> Unit,
) {
    val view = LocalView.current
    val uriHandler = LocalUriHandler.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var invite by remember { mutableStateOf("") }
    var providerChoice by remember { mutableStateOf<SyncNetworkProvider?>(null) }
    val inviteLink = remember(invite) { SyncLinks.parse(invite) as? SyncInviteLink }
    val provider = providerChoice ?: inviteLink?.let(syncEngine::networkProvider)
        ?: SyncNetworkProvider.Cloudflare
    val discoverCloudflare = provider == SyncNetworkProvider.Cloudflare && invite.isBlank()
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.background)
            .imePadding(),
    ) {
        FormTopBar(title = "Connect to your Yank server", onClose = onClose)
        Column(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = YankSpace.s4, vertical = YankSpace.s5),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
        ) {
            YankField(
                label = if (provider == SyncNetworkProvider.Cloudflare) "Invite link (optional)" else "Invite link",
                value = invite,
                enabled = !busy,
                onValueChange = {
                    invite = it
                    errorText = null
                },
                placeholder = INVITE_HINT,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false),
            )
            NetworkProviderPicker(syncEngine, provider, enabled = !busy) {
                providerChoice = it
                errorText = null
            }
            if (discoverCloudflare) {
                Text(
                    text = "Allow Cloudflare Workers KV read access to find your setup invite.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
            }
            errorText?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
        }
        PrimaryButton(
            label = when {
                busy -> "Connecting…"
                discoverCloudflare -> "Sign in to Cloudflare"
                else -> "Connect"
            },
            enabled = !busy && (discoverCloudflare || invite.isNotBlank()),
            onClick = {
                if (!discoverCloudflare && inviteLink == null) {
                    errorText = "That is not an invite link"
                    performYankHaptic(view, YankHaptic.REJECT)
                    return@PrimaryButton
                }
                busy = true
                errorText = null
                scope.launch {
                    try {
                        syncEngine.connectFirstDevice(inviteLink, provider, uriHandler::openUri)
                        performYankHaptic(view, YankHaptic.CONFIRM)
                        onDone()
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        errorText = error.message ?: "Could not connect"
                        performYankHaptic(view, YankHaptic.REJECT)
                    } finally {
                        busy = false
                    }
                }
            },
            modifier = Modifier
                .navigationBarsPadding()
                .padding(start = YankSpace.s4, end = YankSpace.s4, bottom = YankSpace.s5),
        )
    }
}

@Composable
internal fun NetworkProviderPicker(
    syncEngine: SyncEngine,
    selected: SyncNetworkProvider,
    enabled: Boolean = true,
    onChoose: (SyncNetworkProvider) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    Column {
        Box {
            GroupRow(
                title = "Connect using",
                value = selected.label,
                showChevron = enabled,
                divider = false,
                onClick = if (enabled) { { expanded = true } } else null,
            )
            DropdownMenu(expanded = expanded && enabled, onDismissRequest = { expanded = false }) {
                Column(Modifier.selectableGroup()) {
                    for (provider in SyncNetworkProvider.entries) {
                        YankChoiceRow(selected = provider == selected, onClick = {
                            expanded = false
                            onChoose(provider)
                        }) {
                            Text(provider.label, fontSize = YankType.body)
                        }
                    }
                }
            }
        }
        if (selected == SyncNetworkProvider.Cloudflare) {
            var showOptions by remember { mutableStateOf(false) }
            GroupRow(
                title = "Cloudflare options",
                showChevron = enabled,
                divider = false,
                onClick = if (enabled) { { showOptions = true } } else null,
            )
            if (showOptions) CloudflareOptionsDialog(syncEngine, onDismiss = { showOptions = false })
        }
    }
}

@Composable
private fun CloudflareOptionsDialog(syncEngine: SyncEngine, onDismiss: () -> Unit) {
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current
    var clientId by remember { mutableStateOf(syncEngine.cloudflareClientId()) }
    var saving by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<Exception?>(null) }

    AlertDialog(
        onDismissRequest = { if (!saving) onDismiss() },
        title = { Text("Cloudflare options") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
            ) {
                YankField(
                    label = "Device client ID",
                    value = clientId,
                    onValueChange = {
                        clientId = it
                        error = null
                    },
                    enabled = !saving,
                    isError = error is IllegalArgumentException,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii, autoCorrectEnabled = false),
                )
                Text(
                    text = error?.message ?: "Use 32 hexadecimal characters. Save a blank field to use Yank’s client ID.",
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    fontSize = YankType.meta,
                    color = if (error == null) colors.text2 else colors.bad,
                )
            }
        },
        confirmButton = {
            YankSecondaryButton(
                enabled = !saving,
                onClick = {
                    val value = clientId
                    saving = true
                    scope.launch {
                        try {
                            syncEngine.setCloudflareClientId(value)
                            onDismiss()
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            error = failure
                        } finally {
                            saving = false
                        }
                    }
                },
            ) { Text("Save") }
        },
        dismissButton = { YankSecondaryButton(onClick = onDismiss, enabled = !saving) { Text("Cancel") } },
    )
}
