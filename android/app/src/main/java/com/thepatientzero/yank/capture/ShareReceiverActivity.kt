// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.widget.Toast
import com.thepatientzero.yank.YankApplication
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class ShareReceiverActivity : Activity() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val app = application as YankApplication
        val action = intent?.action
        val mime = intent?.type
        if (action != Intent.ACTION_SEND || mime == null) {
            finish()
            return
        }

        val callingPkg = referrer?.host?.takeIf { it != packageName }
        val callingLabel = callingPkg?.let { resolveAppName(it) } ?: "Share sheet"

        scope.launch {
            var toastMessage = "Nothing to save"
            val saved = when {
                mime.startsWith("image/", ignoreCase = true) -> {
                    val streamUri = readStreamUri(intent)
                    if (streamUri == null || !ClipboardCapture.isAllowedExternalImageUri(this@ShareReceiverActivity, streamUri, intent.flags)) {
                        Log.w(TAG, "Rejected untrusted or ungranted image share URI")
                        toastMessage = "Could not read shared image"
                        false
                    } else {
                        when (val outcome = withContext(Dispatchers.IO) {
                            ClipboardCapture.readValidatedImageBytes(this@ShareReceiverActivity, streamUri)
                        }) {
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
                                toastMessage = "Image is too large to save"
                                false
                            }
                            ImageReadOutcome.InvalidOrUnreadable -> {
                                toastMessage = "Could not read shared image"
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

            app.clipRepository.pruneByRetention(app.settingsStore.settings.value.retention)
            if (saved) {
                app.syncEngine.requestBackgroundSync()
                Toast.makeText(this@ShareReceiverActivity, "Saved to Yank", Toast.LENGTH_SHORT).show()
            } else {
                Toast.makeText(this@ShareReceiverActivity, toastMessage, Toast.LENGTH_SHORT).show()
            }
            finish()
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
