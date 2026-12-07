// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.lifecycleScope
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class ShareReceiverActivity : ComponentActivity() {
    private val app: YankApplication get() = requireNotNull(application as? YankApplication)
    private var failureTitle by mutableStateOf(SAVE_FAILED_TITLE)
    private var failureMessage by mutableStateOf<String?>(null)
    private var savedClip by mutableStateOf<ClipEntity?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val action = intent?.action
        val mime = intent?.type
        if (action != Intent.ACTION_SEND || mime == null) {
            finish()
            return
        }

        setContent {
            YankTheme {
                val message = failureMessage
                val clip = savedClip
                if (message != null) {
                    AlertDialog(
                        onDismissRequest = { finish() },
                        title = { Text(failureTitle) },
                        text = { Text(message) },
                        confirmButton = {
                            TextButton(onClick = { finish() }) {
                                Text("Close")
                            }
                        },
                    )
                } else if (clip != null) {
                    SavedSheet(
                        preview = ClipRepository.displayTitle(clip),
                        onUndo = { undoSave(clip) },
                        onDone = { finish() },
                    )
                }
            }
        }

        val callingPkg = referrer?.host?.takeIf { it != packageName }
        val callingLabel = callingPkg?.let { resolveAppName(it) } ?: "Share sheet"

        lifecycleScope.launch {
            var errorReason = "Nothing to save."
            val saved: ClipEntity? = when {
                mime.startsWith("image/", ignoreCase = true) -> {
                    val streamUri = readStreamUri(intent)
                    if (
                        streamUri == null ||
                        !ClipboardCapture.isAllowedExternalImageUri(this@ShareReceiverActivity, streamUri, intent.flags)
                    ) {
                        Log.w(TAG, "Rejected untrusted or ungranted image share URI")
                        errorReason = "Could not read the shared image."
                        null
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
                                )
                            }
                            ImageReadOutcome.TooLarge -> {
                                errorReason = "Image is too large to save."
                                null
                            }
                            ImageReadOutcome.InvalidOrUnreadable -> {
                                errorReason = "Could not read the shared image."
                                null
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
                        )
                    } else {
                        null
                    }
                }
            }

            app.clipRepository.pruneHistory(app.settingsStore.settings.value.retention)
            if (saved != null) {
                app.syncEngine.requestBackgroundSync()
                savedClip = saved
            } else {
                failureMessage = errorReason
            }
        }
    }

    private fun undoSave(clip: ClipEntity) {
        lifecycleScope.launch {
            try {
                val ids = setOf(clip.id)
                app.clipRepository.markPendingDeleteMany(ids)
                if (app.clipRepository.commitPendingDeleteMany(ids)) {
                    app.syncEngine.requestBackgroundSync()
                }
                finish()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not undo the saved clip: ${error.message}", error)
                failureTitle = UNDO_FAILED_TITLE
                failureMessage = error.message ?: "The clip is still in Yank."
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
        private const val SAVE_FAILED_TITLE = "Could not save clip"
        private const val UNDO_FAILED_TITLE = "Could not undo"
    }
}

private const val SHEET_DISMISS_MS = 5_000L
private const val SCRIM_ALPHA = 0.2f
private val CHECK_BADGE = 28.dp
private val CHECK_ICON = 16.dp
private val SHEET_BUTTON = 48.dp

@Composable
private fun SavedSheet(
    preview: String,
    onUndo: () -> Unit,
    onDone: () -> Unit,
) {
    val colors = LocalYankColors.current
    LaunchedEffect(Unit) {
        delay(SHEET_DISMISS_MS)
        onDone()
    }
    Box(modifier = Modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = SCRIM_ALPHA))
                .clickable(onClick = onDone),
        )
        Surface(
            shape = RoundedCornerShape(topStart = YankRadius.sheet, topEnd = YankRadius.sheet),
            color = MaterialTheme.colorScheme.surface,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier
                    .navigationBarsPadding()
                    .padding(YankSpace.s5),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
                ) {
                    Box(
                        modifier = Modifier
                            .size(CHECK_BADGE)
                            .clip(CircleShape)
                            .background(colors.ok),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Outlined.Check,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(CHECK_ICON),
                        )
                    }
                    Text(
                        text = "Saved to Yank",
                        fontSize = YankType.body,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
                Text(
                    text = preview,
                    fontSize = YankType.body,
                    color = colors.text2,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = YankSpace.s3),
                )
                Spacer(modifier = Modifier.height(YankSpace.s5))
                Row(horizontalArrangement = Arrangement.spacedBy(YankSpace.s2)) {
                    Button(
                        onClick = onUndo,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = colors.field,
                            contentColor = MaterialTheme.colorScheme.onSurface,
                        ),
                        modifier = Modifier
                            .weight(1f)
                            .height(SHEET_BUTTON),
                    ) {
                        Text("Undo")
                    }
                    Button(
                        onClick = onDone,
                        shape = CircleShape,
                        modifier = Modifier
                            .weight(1f)
                            .height(SHEET_BUTTON),
                    ) {
                        Text("Done")
                    }
                }
            }
        }
    }
}
