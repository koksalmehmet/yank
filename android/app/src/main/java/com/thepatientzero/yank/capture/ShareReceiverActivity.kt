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
import com.thepatientzero.yank.data.LinkCleaner
import com.thepatientzero.yank.data.PageFetcher
import com.thepatientzero.yank.data.SaveFileResult
import com.thepatientzero.yank.data.SavedRecord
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
    private var savedItem by mutableStateOf<ShareOutcome.Done?>(null)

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
                val item = savedItem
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
                } else if (item != null) {
                    SavedSheet(
                        heading = if (item.alreadySaved) "Already in Saved" else "Saved to Yank",
                        preview = item.name,
                        canUndo = !item.alreadySaved,
                        onUndo = { undoSave(item) },
                        onDone = { finish() },
                    )
                }
            }
        }

        lifecycleScope.launch {
            val outcome = withContext(Dispatchers.IO) { saveShared(intent) }
            app.syncEngine.requestBackgroundSync()
            when (outcome) {
                is ShareOutcome.Failed -> failureMessage = outcome.message
                is ShareOutcome.Done -> savedItem = outcome
            }
        }
    }

    /** Puts what was shared into Saved: a file, a page for a link, or a note for any other text. */
    private suspend fun saveShared(intent: Intent): ShareOutcome {
        val saved = app.clipRepository.saved
        val streamUri = readStreamUri(intent)
        if (streamUri != null) {
            if (!ClipboardCapture.isAllowedExternalFileUri(this, streamUri, intent.flags)) {
                Log.w(TAG, "Rejected untrusted or ungranted share URI")
                return ShareOutcome.Failed("Could not read the shared file.")
            }
            return when (val result = saved.saveFile(streamUri, SavedRecord.ORIGIN_SHARE, kept = true)) {
                is SaveFileResult.Saved -> ShareOutcome.Done(result.item.name, result.item.id, alreadySaved = false)
                is SaveFileResult.AlreadySaved -> ShareOutcome.Done(result.item.name, result.item.id, alreadySaved = true)
                is SaveFileResult.Failed -> ShareOutcome.Failed(result.message)
            }
        }
        val text = (intent.getStringExtra(Intent.EXTRA_TEXT) ?: intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString())
            ?.trim()
        if (text.isNullOrEmpty()) return ShareOutcome.Failed("Nothing to save.")
        val lines = text.lines().map { it.trim() }.filter { it.isNotEmpty() }
        val linkLine = lines.lastOrNull()?.takeIf { WEB_ADDRESS.matches(it) && lines.size <= MAX_LINES_AROUND_LINK }
        if (linkLine != null) {
            val address = LinkCleaner.load(this).clean(linkLine)
            val title = (intent.getStringExtra(Intent.EXTRA_SUBJECT)?.takeIf { it.isNotBlank() }
                ?: lines.dropLast(1).joinToString(" ").takeIf { it.isNotBlank() })
            val existing = saved.existingPage(address)
            val item = saved.savePage(address, title ?: existing?.name ?: address, readableText = null)
                ?: return ShareOutcome.Failed("Could not save this link.")
            val application = app
            application.applicationScope.launch { readPageLater(application, address, title) }
            return ShareOutcome.Done(item.name, item.id, alreadySaved = existing != null)
        }
        saved.existingNote(text)?.let { return ShareOutcome.Done(it.name, it.id, alreadySaved = true) }
        val note = saved.createNote(text) ?: return ShareOutcome.Failed("This text is too long for a note.")
        return ShareOutcome.Done(note.name, note.id, alreadySaved = false)
    }

    private fun undoSave(item: ShareOutcome.Done) {
        lifecycleScope.launch {
            try {
                app.clipRepository.saved.delete(item.id)
                app.syncEngine.requestBackgroundSync()
                finish()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not undo the save: ${error.message}", error)
                failureTitle = UNDO_FAILED_TITLE
                failureMessage = error.message ?: "The item is still in Saved."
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

    companion object {
        private const val TAG = "YankShareReceiver"
        private const val MAX_LINES_AROUND_LINK = 3
        private const val SAVE_FAILED_TITLE = "Could not save"
        private val WEB_ADDRESS = Regex("^https?://\\S+$", RegexOption.IGNORE_CASE)
        private const val UNDO_FAILED_TITLE = "Could not undo"
    }
}

/** Reads the page after the sheet is up, so sharing never waits for a slow site, and saves what it found. */
private suspend fun readPageLater(app: YankApplication, address: String, subject: String?) {
    val page = PageFetcher.fetch(address) ?: return
    if (page.text.isBlank()) return
    app.clipRepository.saved.savePage(address, subject ?: page.title.ifBlank { address }, page.text)
    app.syncEngine.requestBackgroundSync()
}

/** What sharing came to: an item in Saved, or the reason there is none. */
private sealed interface ShareOutcome {
    data class Done(val name: String, val id: String, val alreadySaved: Boolean) : ShareOutcome

    data class Failed(val message: String) : ShareOutcome
}

private const val SHEET_DISMISS_MS = 5_000L
private const val SCRIM_ALPHA = 0.2f
private val CHECK_BADGE = 28.dp
private val CHECK_ICON = 16.dp
private val SHEET_BUTTON = 48.dp

@Composable
private fun SavedSheet(
    heading: String,
    preview: String,
    canUndo: Boolean,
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
                        text = heading,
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
                    if (canUndo) Button(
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
