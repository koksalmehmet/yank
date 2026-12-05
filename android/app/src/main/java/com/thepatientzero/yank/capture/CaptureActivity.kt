// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.lifecycleScope
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.ui.theme.YankTheme
import kotlinx.coroutines.launch

class CaptureActivity : ComponentActivity() {
    private val app: YankApplication get() = requireNotNull(application as? YankApplication)
    private var captured = false
    private var failureMessage by mutableStateOf<String?>(null)
    private var canRetry by mutableStateOf(false)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            val settings by app.settingsStore.settings.collectAsState()
            val message = failureMessage
            if (message != null) {
                YankTheme(
                    accent = settings.accent,
                    useDynamicColor = settings.useDynamicColor,
                    hapticsEnabled = settings.hapticsEnabled,
                ) {
                    AlertDialog(
                        onDismissRequest = { finish() },
                        title = { Text("Could not save clip") },
                        text = { Text(message) },
                        confirmButton = {
                            if (canRetry) {
                                TextButton(onClick = { runCapture() }) {
                                    Text("Try again")
                                }
                            } else {
                                TextButton(onClick = { finish() }) {
                                    Text("Close")
                                }
                            }
                        },
                        dismissButton = if (canRetry) {
                            {
                                TextButton(onClick = { finish() }) {
                                    Text("Close")
                                }
                            }
                        } else {
                            null
                        },
                    )
                }
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || captured) return
        captured = true
        runCapture()
    }

    private fun runCapture() {
        failureMessage = null
        val currentSettings = app.settingsStore.settings.value
        lifecycleScope.launch {
            when (
                val result = ClipboardCapture.captureCurrentClipboard(
                    context = this@CaptureActivity,
                    repository = app.clipRepository,
                    sourceLabel = "Quick tile",
                    retention = currentSettings.retention,
                    historyLimit = currentSettings.historyLimit,
                )
            ) {
                is CaptureResult.Saved -> {
                    app.syncEngine.requestBackgroundSync()
                    Toast.makeText(this@CaptureActivity, "Saved to Yank", Toast.LENGTH_SHORT).show()
                    finish()
                }
                CaptureResult.SkippedDuplicate -> {
                    Toast.makeText(this@CaptureActivity, "Already in Yank", Toast.LENGTH_SHORT).show()
                    finish()
                }
                CaptureResult.SkippedSensitive -> {
                    canRetry = false
                    failureMessage = "Sensitive copies are never saved to Yank."
                }
                CaptureResult.Empty -> {
                    canRetry = true
                    failureMessage = "Your clipboard is empty."
                }
                is CaptureResult.FailedImageRead -> {
                    canRetry = true
                    failureMessage = result.reason
                }
            }
        }
    }
}
