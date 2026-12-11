// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import com.thepatientzero.yank.data.AiProvider
import com.thepatientzero.yank.data.AiProviderException
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

/** The person's own service for summaries, answers and speech: its address, the models to ask, and the API key. */
@Composable
fun ProviderDialog(provider: AiProvider, onDismiss: () -> Unit) {
    val colors = LocalYankColors.current
    val config by provider.config.collectAsState()
    var address by remember { mutableStateOf(config.address) }
    var model by remember { mutableStateOf(config.model) }
    var speechModel by remember { mutableStateOf(config.speechModel) }
    var key by remember { mutableStateOf(provider.key) }
    var problem by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Your provider") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s3), modifier = Modifier.verticalScroll(rememberScrollState())) {
                YankField(
                    label = "Address",
                    value = address,
                    onValueChange = { address = it; problem = null },
                    placeholder = "https://example.com/v1",
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                )
                Text(
                    text = "A page, a meeting you ask about, or speech you turn on for it goes to this address and nowhere else.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
                YankField(label = "Model", value = model, onValueChange = { model = it; problem = null })
                YankField(
                    label = "Speech model",
                    value = speechModel,
                    onValueChange = { speechModel = it; problem = null },
                    placeholder = AiProvider.DEFAULT_SPEECH_MODEL,
                )
                YankField(
                    label = "API key",
                    value = key,
                    onValueChange = { key = it; problem = null },
                    secret = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                )
                problem?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
            }
        },
        confirmButton = {
            YankSecondaryButton(onClick = {
                try {
                    val hostChanged = AiProvider.parseAddress(address)?.host != config.endpoint?.host
                    provider.save(address, model, speechModel, if (hostChanged && key == provider.key) "" else key)
                    onDismiss()
                } catch (error: AiProviderException) {
                    problem = error.message
                }
            }) { Text("Save") }
        },
        dismissButton = { YankSecondaryButton(onClick = onDismiss) { Text("Cancel") } },
    )
}
