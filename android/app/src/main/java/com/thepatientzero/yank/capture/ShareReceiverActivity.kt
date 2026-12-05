// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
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
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class ShareReceiverActivity : ComponentActivity() {
    private val app: YankApplication get() = requireNotNull(application as? YankApplication)
    private var failureMessage by mutableStateOf<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val action = intent?.action
        val mime = intent?.type
        if (action != Intent.ACTION_SEND || mime == null) {
            finish()
            return
        }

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
                            TextButton(onClick = { finish() }) {
                                Text("Close")
                            }
                        },
                    )
                }
            }
        }

        val callingPkg = referrer?.host?.takeIf { it != packageName }
        val callingLabel = callingPkg?.let { resolveAppName(it) } ?: "Share sheet"

        lifecycleScope.launch {
            var errorReason = "Nothing to save."
            val saved = when {
                mime.startsWith("image/", ignoreCase = true) -> {
                    val streamUri = readStreamUri(intent)
                    if (
                        streamUri == null ||
                        !ClipboardCapture.isAllowedExternalImageUri(this@ShareReceiverActivity, streamUri, intent.flags)
                    ) {
                        Log.w(TAG, "Rejected untrusted or ungranted image share URI")
                        errorReason = "Could not read the shared image."
                        false
                    } else {
                        when (
                            val outcome = withContext(Dispatchers.IO) {
                                ClipboardCapture.readValidatedImageBytes(this@ShareReceiverActivity, streamUri)
                            }
                        ) {
                            is ImageReadOutcome.Success -> {
                                val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
                                app.clipRepository.saveImageClip(
                                    bytes = outcome.bytes,
                                    title = subject,
                                    sourceApp = callingLabel,
                                    sourcePackage = callingPkg,
                                    dedupWithLatest = false,
                                ) != null
                            }
                            ImageReadOutcome.TooLarge -> {
                                errorReason = "Image is too large to save."
                                false
                            }
                            ImageReadOutcome.InvalidOrUnreadable -> {
                                errorReason = "Could not read the shared image."
                                false
                            }
                        }
                    }
                }
                else -> {
                    val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                        ?: intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
                    if (!text.isNullOrBlank()) {
                        app.clipRepository.saveTextClip(
                            text = text,
                            sourceApp = callingLabel,
                            sourcePackage = callingPkg,
                            dedupWithLatest = false,
                        ) != null
                    } else {
                        false
                    }
                }
            }

            val currentSettings = app.settingsStore.settings.value
            app.clipRepository.pruneHistory(currentSettings.retention, currentSettings.historyLimit)
            if (saved) {
                app.syncEngine.requestBackgroundSync()
                Toast.makeText(this@ShareReceiverActivity, "Saved to Yank", Toast.LENGTH_SHORT).show()
                finish()
            } else {
                failureMessage = errorReason
            }
        }
    }

    private fun readStreamUri(intent: Intent): Uri? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }
    }

    private fun resolveAppName(pkg: String): String? {
        return try {
            val info = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(info).toString()
        } catch (error: Exception) {
            Log.w(TAG, "Unable to resolve calling app name for $pkg: ${error.message}")
            null
        }
    }

    companion object {
        private const val TAG = "YankShareReceiver"
    }
}
