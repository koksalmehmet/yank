// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.speech

import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.speech.ModelState
import com.thepatientzero.yank.speech.SpeechEngine
import com.thepatientzero.yank.speech.SpeechModelStore
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.theme.YankSpace
import kotlinx.coroutines.launch

@Composable
fun SpeechModelSetup(models: SpeechModelStore) {
    if (!SpeechEngine.isAvailable) return
    val model = models.catalog.default
    val states = models.catalog.speechModels.map { models.state(it).collectAsState().value }
    if (states.any { it is ModelState.Ready }) return
    val state = models.state(model).collectAsState().value
    val scope = (LocalContext.current.applicationContext as YankApplication).applicationScope
    val loading = state as? ModelState.Loading
    Spacer(modifier = Modifier.height(YankSpace.s4))
    GroupCard {
        GroupRow(
            title = "Get the speech model",
            subtitle = when {
                loading != null -> "Getting ${model.label}… ${loading.percent}%"
                state is ModelState.Failed -> state.message
                else -> "${model.label}, ${model.megabytes} MB, once. After that dictation works with no network."
            },
            subtitleIsProblem = state is ModelState.Failed,
            divider = false,
            trailing = {
                if (loading == null) {
                    YankButton(onClick = { scope.launch { models.download(model) } }) {
                        Text(if (state is ModelState.Failed) "Try again" else "Get it")
                    }
                }
            },
        )
    }
}
