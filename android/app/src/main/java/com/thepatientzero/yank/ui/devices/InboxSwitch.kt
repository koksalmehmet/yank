// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.devices

import android.util.Log
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.sync.InboxTokenInfo
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankSwitch
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val INBOX_TAG = "YankInboxSwitch"
private const val COPIED_LABEL_MS = 1500L
private const val EMAIL_KIND = "email"
private const val WEBHOOK_KIND = "webhook"
private const val EMAIL_TOKEN_NAME = "Email"
private const val WEBHOOK_TOKEN_NAME = "Send to Yank by email"
private const val EMAIL_INTAKE_PATH = "/v1/inbox/email"
private const val EMAIL_ADDRESS_LABEL = "Email intake URL (POST message/rfc822)"
private const val EMAIL_TOKEN_LABEL = "Email bearer token (YANK_EMAIL_TOKEN)"
private const val WEBHOOK_KEY_LABEL = "Webhook send key (YANK_SEND_KEY)"

private class CopyField(val label: String, val value: String)

private fun isEmailToken(token: InboxTokenInfo): Boolean = token.kind == EMAIL_KIND

/** The webhook token the switch made; other webhook tokens belong to the person. */
private fun isSwitchWebhook(token: InboxTokenInfo): Boolean = token.kind == WEBHOOK_KIND && token.name == WEBHOOK_TOKEN_NAME

/** A token the switch owns: the email token and the webhook token it made. */
private fun isSwitchToken(token: InboxTokenInfo): Boolean = isEmailToken(token) || isSwitchWebhook(token)

/**
 * The "Send to Yank by email" switch: one email token and one webhook token behind a single control.
 * Turning it on shows the email address, the email token and the webhook send key once.
 */
@Composable
internal fun InboxSwitchRow(
    syncEngine: SyncEngine,
    repository: ClipRepository,
    serverAddress: String,
    onProblem: (String?) -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var tokens by remember { mutableStateOf<List<InboxTokenInfo>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var busy by remember { mutableStateOf(false) }
    var offOpen by remember { mutableStateOf(false) }
    var created by remember { mutableStateOf<List<CopyField>?>(null) }
    var copiedLabel by remember { mutableStateOf<String?>(null) }
    var copyNonce by remember { mutableIntStateOf(0) }
    var copyError by remember { mutableStateOf<String?>(null) }

    suspend fun refresh() {
        try {
            tokens = syncEngine.listInboxTokens()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(INBOX_TAG, "Could not load inbox tokens: ${error.message}", error)
            onProblem("Could not load this setting.")
        } finally {
            loading = false
        }
    }

    LaunchedEffect(Unit) { refresh() }

    LaunchedEffect(copyNonce) {
        if (copyNonce > 0) {
            delay(COPIED_LABEL_MS)
            copiedLabel = null
        }
    }

    suspend fun undoTokens(ids: List<String>) {
        for (id in ids) {
            try {
                syncEngine.deleteInboxToken(id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(INBOX_TAG, "Could not remove a half-made inbox token: ${error.message}", error)
            }
        }
    }

    fun turnOn() {
        if (busy) return
        busy = true
        onProblem(null)
        scope.launch {
            val madeIds = mutableListOf<String>()
            try {
                val email = syncEngine.createInboxToken(EMAIL_TOKEN_NAME, EMAIL_KIND)
                madeIds += email.id
                val webhook = syncEngine.createInboxToken(WEBHOOK_TOKEN_NAME, WEBHOOK_KIND)
                madeIds += webhook.id
                created = listOf(
                    CopyField(EMAIL_ADDRESS_LABEL, serverAddress.trimEnd('/') + EMAIL_INTAKE_PATH),
                    CopyField(EMAIL_TOKEN_LABEL, email.token),
                    CopyField(WEBHOOK_KEY_LABEL, webhook.token),
                )
                performYankHaptic(view, YankHaptic.CONFIRM)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(INBOX_TAG, "Could not turn on sending by email: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                onProblem("Could not turn this on. Try again.")
                undoTokens(madeIds)
            } finally {
                busy = false
                refresh()
            }
        }
    }

    fun turnOff() {
        if (busy) return
        busy = true
        onProblem(null)
        scope.launch {
            try {
                for (token in tokens.filter(::isSwitchToken)) {
                    syncEngine.deleteInboxToken(token.id)
                }
                performYankHaptic(view, YankHaptic.CONFIRM)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(INBOX_TAG, "Could not turn off sending by email: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                onProblem("Could not turn this off. Try again.")
            } finally {
                offOpen = false
                busy = false
                refresh()
            }
        }
    }

    fun revoke(token: InboxTokenInfo) {
        if (busy) return
        busy = true
        onProblem(null)
        scope.launch {
            try {
                syncEngine.deleteInboxToken(token.id)
                performYankHaptic(view, YankHaptic.CONFIRM)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(INBOX_TAG, "Could not revoke an inbox token: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                onProblem("Could not revoke ${token.name}. Try again.")
            } finally {
                busy = false
                refresh()
            }
        }
    }

    val otherTokens = tokens.filterNot(::isSwitchToken)

    GroupRow(
        title = "Send to Yank by email",
        divider = otherTokens.isNotEmpty(),
        trailing = {
            YankSwitch(
                checked = tokens.any(::isEmailToken),
                onCheckedChange = { turnedOn ->
                    if (!loading && !busy) {
                        if (turnedOn) {
                            turnOn()
                        } else {
                            offOpen = true
                        }
                    }
                },
            )
        },
    )

    if (otherTokens.isNotEmpty()) {
        Text(
            text = "Other tokens",
            fontSize = YankType.meta,
            color = colors.text2,
            modifier = Modifier.padding(start = YankSpace.s4, end = YankSpace.s4, top = YankSpace.s3),
        )
        otherTokens.forEachIndexed { index, token ->
            GroupRow(
                title = token.name,
                divider = index < otherTokens.lastIndex,
                trailing = {
                    YankSecondaryButton(
                        enabled = !busy,
                        modifier = Modifier.semantics { contentDescription = "Revoke ${token.name}" },
                        onClick = { revoke(token) },
                    ) {
                        Text(text = "Revoke", color = colors.bad)
                    }
                },
            )
        }
    }

    if (offOpen) {
        AlertDialog(
            onDismissRequest = { if (!busy) offOpen = false },
            title = { Text("Turn off sending by email?") },
            text = { Text("The email address and the webhook address stop working straight away.") },
            confirmButton = {
                YankSecondaryButton(enabled = !busy, onClick = { turnOff() }) {
                    Text(text = if (busy) "Turning off…" else "Turn off", color = colors.bad)
                }
            },
            dismissButton = {
                YankSecondaryButton(enabled = !busy, onClick = { offOpen = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    val fields = created
    if (fields != null) {
        AlertDialog(
            onDismissRequest = {},
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            title = { Text("Send to Yank by email") },
            text = {
                Column(
                    modifier = Modifier.verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(YankSpace.s4),
                ) {
                    Text(text = "Shown once. Save these before closing.", fontSize = YankType.body, color = colors.text2)
                    fields.forEach { field ->
                        Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s1)) {
                            Text(text = field.label, fontSize = YankType.meta, color = colors.text2)
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
                            ) {
                                Text(
                                    text = field.value,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = YankType.meta,
                                    modifier = Modifier.weight(1f),
                                )
                                YankSecondaryButton(
                                    modifier = Modifier.semantics { contentDescription = "Copy ${field.label}" },
                                    onClick = {
                                        if (ClipboardCapture.copyPlainText(context, repository, field.value, sensitive = true)) {
                                            copyError = null
                                            copiedLabel = field.label
                                            copyNonce += 1
                                            performYankHaptic(view, YankHaptic.CONFIRM)
                                        } else {
                                            copiedLabel = null
                                            copyError = "Could not copy ${field.label}."
                                            performYankHaptic(view, YankHaptic.REJECT)
                                        }
                                    },
                                ) {
                                    Text(text = if (copiedLabel == field.label) "Copied" else "Copy", color = colors.text)
                                }
                            }
                        }
                    }
                    copyError?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
                }
            },
            confirmButton = {
                YankSecondaryButton(
                    onClick = {
                        created = null
                        copiedLabel = null
                        copyError = null
                    },
                ) {
                    Text("Done")
                }
            },
        )
    }
}
