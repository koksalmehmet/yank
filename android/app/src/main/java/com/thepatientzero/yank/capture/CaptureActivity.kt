// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.app.Activity
import android.os.Bundle
import android.widget.Toast
import com.thepatientzero.yank.YankApplication
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

class CaptureActivity : Activity() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var captured = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
    }

    // Android grants clipboard read only after the activity window gains focus.
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || captured) return
        captured = true
        val app = application as YankApplication
        scope.launch {
            val message = when (
                val result = ClipboardCapture.captureCurrentClipboard(
                    context = this@CaptureActivity,
                    repository = app.clipRepository,
                    sourceLabel = "Quick tile",
                    retention = app.settingsStore.settings.value.retention,
                )
            ) {
                is CaptureResult.Saved -> {
                    app.syncEngine.requestBackgroundSync()
                    "Saved to Yank"
                }
                CaptureResult.SkippedSensitive -> "Skipped sensitive clipboard"
                CaptureResult.SkippedDuplicate -> "Already in Yank"
                CaptureResult.Empty -> "Clipboard is empty"
                is CaptureResult.FailedImageRead -> result.reason
            }
            Toast.makeText(this@CaptureActivity, message, Toast.LENGTH_SHORT).show()
            finish()
        }
    }
}
