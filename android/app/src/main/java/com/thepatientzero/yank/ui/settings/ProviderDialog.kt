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
import androidx.compose.material3.TextButton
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
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

/** The person's own service for summaries and answers: its address, the model to ask, and the API key. */
@Composable
fun ProviderDialog(provider: AiProvider, onDismiss: () -> Unit) {
    val colors = LocalYankColors.current
    val config by provider.config.collectAsState()
    var address by remember { mutableStateOf(config.address) }
    var model by remember { mutableStateOf(config.model) }
    var key by remember { mutableStateOf(provider.key) }
    var problem by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Your provider") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.s3), modifier = Modifier.verticalScroll(rememberScrollState())) {
                Text(
                    text = "Summarise and ask about a saved page with your own service. A page is sent only after you say so.",
                    fontSize = YankType.meta,
                    color = colors.text2,
                )
                YankField(
                    label = "Address",
                    value = address,
                    onValueChange = { address = it; problem = null },
                    placeholder = "https://example.com/v1",
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                )
                YankField(label = "Model", value = model, onValueChange = { model = it; problem = null })
                YankField(
                    label = "API key",
                    value = key,
                    onValueChange = { key = it; problem = null },
                    secret = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                )
                Text(text = "The key is kept on this phone until Yank is closed.", fontSize = YankType.meta, color = colors.text2)
                problem?.let { Text(text = it, fontSize = YankType.meta, color = colors.bad) }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                try {
                    provider.save(address, model, key)
                    onDismiss()
                } catch (error: AiProviderException) {
                    problem = error.message
                }
            }) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}
