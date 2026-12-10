// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.speech

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.flow.first

private const val SCRIM_ALPHA = 0.2f
private const val PREVIEW_LINES = 2

class ReadSelectionActivity : ComponentActivity() {
    private var reader: ReadAloud? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val text = intent?.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()?.trim()
        if (text.isNullOrEmpty()) {
            finish()
            return
        }
        val speaker = ReadAloud(this) { _, _ -> }
        reader = speaker
        setContent {
            YankTheme {
                val state by speaker.state.collectAsState()
                LaunchedEffect(Unit) {
                    speaker.play(text, 0)
                    speaker.state.first { it == ReadAloudState.Idle }
                    finish()
                }
                ReadingSheet(text = text, failure = (state as? ReadAloudState.Failed)?.message, onClose = { finish() })
            }
        }
    }

    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) finish()
    }

    override fun onDestroy() {
        reader?.shutdown()
        reader = null
        super.onDestroy()
    }
}

@Composable
private fun ReadingSheet(text: String, failure: String?, onClose: () -> Unit) {
    val colors = LocalYankColors.current
    Box(modifier = Modifier.fillMaxSize()) {
        Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = SCRIM_ALPHA)).clickable(onClick = onClose))
        Surface(
            shape = RoundedCornerShape(topStart = YankRadius.block, topEnd = YankRadius.block),
            color = MaterialTheme.colorScheme.surface,
            modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth(),
        ) {
            Column(modifier = Modifier.navigationBarsPadding().padding(YankSpace.s5)) {
                Text(text = failure ?: "Reading aloud", style = MaterialTheme.typography.titleMedium, color = if (failure != null) colors.bad else colors.text)
                Text(
                    text = text,
                    fontSize = YankType.body,
                    color = colors.text2,
                    maxLines = PREVIEW_LINES,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = YankSpace.s3),
                )
                Spacer(modifier = Modifier.height(YankSpace.s5))
                YankButton(onClick = onClose, modifier = Modifier.fillMaxWidth()) { Text(if (failure != null) "Close" else "Stop") }
            }
        }
    }
}
