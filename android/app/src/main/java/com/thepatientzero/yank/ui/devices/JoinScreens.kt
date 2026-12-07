// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.input.KeyboardType
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncInviteLink
import com.thepatientzero.yank.sync.SyncLinks
import com.thepatientzero.yank.ui.components.YankField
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
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var server by remember { mutableStateOf("") }
    var key by remember { mutableStateOf("") }
    var showKey by remember { mutableStateOf(false) }
    var showHeaders by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.surface)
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
            errorText?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
            TextButton(enabled = server.isNotBlank(), onClick = { showHeaders = true }) {
                Text(text = "Request headers", color = colors.accentText, fontSize = YankType.body)
            }
        }
        PrimaryButton(
            label = if (busy) "Connecting…" else "Continue",
            enabled = !busy && server.isNotBlank() && key.isNotBlank(),
            onClick = {
                busy = true
                errorText = null
                scope.launch {
                    try {
                        syncEngine.recoverAccount(server, key)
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

    if (showHeaders) {
        RequestHeadersDialog(address = server, syncEngine = syncEngine, onDismiss = { showHeaders = false })
    }
}

/** Connect to your Yank server: the invite link its owner sent, or the server and the enrolment token typed in. */
@Composable
fun ConnectServerScreen(
    syncEngine: SyncEngine,
    onClose: () -> Unit,
    onDone: () -> Unit,
) {
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var invite by remember { mutableStateOf("") }
    var typeItIn by remember { mutableStateOf(false) }
    var server by remember { mutableStateOf("") }
    var token by remember { mutableStateOf("") }
    var showToken by remember { mutableStateOf(false) }
    var showHeaders by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.surface)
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
            if (typeItIn) {
                YankField(
                    label = "Server",
                    value = server,
                    onValueChange = {
                        server = it
                        errorText = null
                    },
                    placeholder = SERVER_HINT,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false),
                )
                YankField(
                    label = "Enrolment token",
                    value = token,
                    onValueChange = {
                        token = it
                        errorText = null
                    },
                    secret = !showToken,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                    trailingIcon = {
                        IconButton(onClick = { showToken = !showToken }) {
                            Icon(
                                imageVector = if (showToken) Icons.Outlined.VisibilityOff else Icons.Outlined.Visibility,
                                contentDescription = if (showToken) "Hide token" else "Show token",
                            )
                        }
                    },
                )
                errorText?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
                TextButton(enabled = server.isNotBlank(), onClick = { showHeaders = true }) {
                    Text(text = "Request headers", color = colors.accentText, fontSize = YankType.body)
                }
                TextButton(onClick = { typeItIn = false }) {
                    Text(text = "Use an invite link", color = colors.accentText, fontSize = YankType.body)
                }
            } else {
                YankField(
                    label = "Invite link",
                    value = invite,
                    onValueChange = {
                        invite = it
                        errorText = null
                    },
                    placeholder = INVITE_HINT,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false),
                )
                Text(
                    text = "Whoever runs the server sends this link. It works once.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
                errorText?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
                TextButton(onClick = { typeItIn = true }) {
                    Text(text = "Enter the server and token yourself", color = colors.accentText, fontSize = YankType.body)
                }
            }
        }
        PrimaryButton(
            label = if (busy) "Connecting…" else "Connect",
            enabled = !busy && if (typeItIn) server.isNotBlank() && token.isNotBlank() else invite.isNotBlank(),
            onClick = {
                val inviteLink = if (typeItIn) null else SyncLinks.parse(invite) as? SyncInviteLink
                if (!typeItIn && inviteLink == null) {
                    errorText = "That is not an invite link"
                    performYankHaptic(view, YankHaptic.REJECT)
                    return@PrimaryButton
                }
                busy = true
                errorText = null
                scope.launch {
                    try {
                        if (inviteLink != null) {
                            syncEngine.createAccountFromInvite(inviteLink)
                        } else {
                            syncEngine.createAccount(server, token)
                        }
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

    if (showHeaders) {
        RequestHeadersDialog(address = server, syncEngine = syncEngine, onDismiss = { showHeaders = false })
    }
}
