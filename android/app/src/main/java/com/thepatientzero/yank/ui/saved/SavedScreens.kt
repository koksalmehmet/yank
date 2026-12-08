// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.saved

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.text.format.DateFormat
import android.text.format.Formatter
import android.util.Log
import androidx.activity.compose.BackHandler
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.data.AiProviderException
import com.thepatientzero.yank.data.LibraryAi
import com.thepatientzero.yank.data.PageFetcher
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SavedRepository
import com.thepatientzero.yank.data.SavedTodo
import com.thepatientzero.yank.speech.MeetingTranscript
import com.thepatientzero.yank.speech.ReadAloud
import com.thepatientzero.yank.speech.ReadAloudState
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** The route argument that means "a note that does not exist yet". */
const val NEW_NOTE_ID = "new"

private const val TAG = "YankSavedScreens"
private const val NOTE_SAVE_DELAY_MS = 600L
private const val NOTE_SIZE_WARNING_BYTES = SavedRecord.MAX_NOTE_BYTES - 1024
private val TOP_BAR_HEIGHT = 56.dp
private val TOP_BAR_SIDE = 48.dp
private val FOOTER_ICON = 18.dp
private val TEXT_MIN_HEIGHT = 240.dp
private const val MIME_TEXT = "text/plain"
private const val MIME_ANY = "*/*"

/** One Saved item on its own screen: a note to write in, a page to read, a file, or a meeting. */
@Composable
fun SavedItemScreen(
    id: String,
    saved: SavedRepository,
    syncEngine: SyncEngine,
    onBack: () -> Unit,
) {
    val item by remember(id) { saved.observe(id) }.collectAsState(initial = null)
    val current = item?.takeIf { !it.deleted }
    when {
        id == NEW_NOTE_ID -> NoteScreen(item = null, saved = saved, onBack = onBack)
        current == null -> ScreenFrame(title = "", onBack = onBack) { CenteredText("This item is gone.") }
        current.kind == SavedRecord.KIND_NOTE -> NoteScreen(item = current, saved = saved, onBack = onBack)
        current.kind == SavedRecord.KIND_PAGE -> PageScreen(current, saved, syncEngine, onBack)
        current.kind == SavedRecord.KIND_FILE -> FileScreen(current, saved, syncEngine, onBack)
        current.kind == SavedRecord.KIND_MEETING -> MeetingScreen(current, saved, syncEngine, onBack)
        else -> ScreenFrame(title = current.name, onBack = onBack) {
            CenteredText("This item was saved by a newer version of Yank.")
        }
    }
}

// Shared pieces

@Composable
private fun ScreenFrame(
    title: String,
    onBack: () -> Unit,
    menu: (@Composable (dismiss: () -> Unit) -> Unit)? = null,
    content: @Composable () -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.surface)
            .statusBarsPadding(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(TOP_BAR_HEIGHT)
                .padding(horizontal = YankSpace.s2),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                IconButton(onClick = onBack) {
                    Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back")
                }
            }
            Text(
                text = title,
                fontSize = YankType.body,
                fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center,
                maxLines = 1,
                overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                if (menu != null) {
                    IconButton(onClick = { menuOpen = true }) {
                        Icon(Icons.Outlined.MoreVert, contentDescription = "More")
                    }
                    DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                        menu { menuOpen = false }
                    }
                }
            }
        }
        Box(modifier = Modifier.weight(1f).fillMaxWidth()) { content() }
    }
}

@Composable
private fun CenteredText(text: String) {
    Box(modifier = Modifier.fillMaxSize().padding(YankSpace.s5), contentAlignment = Alignment.Center) {
        Text(text = text, fontSize = YankType.body, color = LocalYankColors.current.text2, textAlign = TextAlign.Center)
    }
}

@Composable
private fun TextInputDialog(
    title: String,
    label: String,
    initial: String,
    confirmLabel: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    var value by remember { mutableStateOf(initial) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { YankField(label = label, value = value, onValueChange = { value = it }) },
        confirmButton = { TextButton(onClick = { onConfirm(value) }) { Text(confirmLabel) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
private fun ConfirmDeleteDialog(what: String, onDismiss: () -> Unit, onConfirm: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Delete $what?") },
        text = { Text("It is removed from every device you have connected.") },
        confirmButton = { TextButton(onClick = onConfirm) { Text("Delete") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

private enum class ItemDialog { RENAME, GROUP, DELETE }

/** The menu entries and dialogs every kind of item has: rename, group and delete. */
@Composable
private fun rememberCommonItemMenu(
    item: SavedItemEntity,
    saved: SavedRepository,
    what: String,
    onBack: () -> Unit,
    extra: (@Composable (dismiss: () -> Unit) -> Unit)? = null,
): @Composable (dismiss: () -> Unit) -> Unit {
    val scope = rememberCoroutineScope()
    var dialog by remember { mutableStateOf<ItemDialog?>(null) }
    when (dialog) {
        ItemDialog.RENAME -> TextInputDialog(
            title = "Rename",
            label = "Name",
            initial = item.name,
            confirmLabel = "Save",
            onDismiss = { dialog = null },
            onConfirm = { name ->
                dialog = null
                if (name.isNotBlank()) scope.launch { saved.rename(item.id, name) }
            },
        )
        ItemDialog.GROUP -> TextInputDialog(
            title = "Group",
            label = "Group name",
            initial = item.group.orEmpty(),
            confirmLabel = "Save",
            onDismiss = { dialog = null },
            onConfirm = { group ->
                dialog = null
                scope.launch { saved.setGroup(item.id, group.trim().ifEmpty { null }) }
            },
        )
        ItemDialog.DELETE -> ConfirmDeleteDialog(
            what = what,
            onDismiss = { dialog = null },
            onConfirm = {
                dialog = null
                scope.launch {
                    saved.delete(item.id)
                    onBack()
                }
            },
        )
        null -> Unit
    }
    return { dismiss ->
        extra?.invoke(dismiss)
        DropdownMenuItem(text = { Text("Rename") }, onClick = { dismiss(); dialog = ItemDialog.RENAME })
        DropdownMenuItem(
            text = { Text(if (item.group == null) "Add to a group" else "Change group") },
            onClick = { dismiss(); dialog = ItemDialog.GROUP },
        )
        DropdownMenuItem(text = { Text("Delete") }, onClick = { dismiss(); dialog = ItemDialog.DELETE })
    }
}

private fun copyText(context: Context, text: String) {
    val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    manager.setPrimaryClip(ClipData.newPlainText("Yank", text))
}

private fun shareText(context: Context, text: String) {
    context.startActivity(
        Intent.createChooser(Intent(Intent.ACTION_SEND).setType(MIME_TEXT).putExtra(Intent.EXTRA_TEXT, text), null),
    )
}

@Composable
private fun SectionLabel(text: String) {
    Text(
        text = text,
        fontSize = YankType.meta,
        fontWeight = FontWeight.Medium,
        color = LocalYankColors.current.text2,
        modifier = Modifier.padding(top = YankSpace.s4, bottom = YankSpace.s1),
    )
}

@Composable
private fun ActionRow(vararg actions: Pair<String, () -> Unit>) {
    Row(horizontalArrangement = Arrangement.spacedBy(YankSpace.s2), modifier = Modifier.padding(top = YankSpace.s3)) {
        for ((label, onClick) in actions) {
            TextButton(onClick = onClick) {
                Text(label, fontSize = YankType.body, fontWeight = FontWeight.SemiBold, color = LocalYankColors.current.accentText)
            }
        }
    }
}

private fun timeLabel(context: Context, ms: Long): String =
    DateFormat.getMediumDateFormat(context).format(Date(ms)) + " " + DateFormat.getTimeFormat(context).format(Date(ms))

// Notes

@Composable
private fun NoteScreen(item: SavedItemEntity?, saved: SavedRepository, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    var noteId by remember { mutableStateOf(item?.id) }
    var text by remember { mutableStateOf("") }
    var loaded by remember { mutableStateOf(item == null) }
    var lastSaved by remember { mutableStateOf<String?>(null) }
    var tooLong by remember { mutableStateOf(false) }

    LaunchedEffect(item?.id) {
        if (item != null && !loaded) {
            text = item.record()?.text.orEmpty()
            lastSaved = text
            loaded = true
        }
    }

    suspend fun persist() {
        if (!loaded || text == lastSaved) return
        val id = noteId
        val result = when {
            id == null && text.isNotBlank() -> saved.createNote(text)?.also { noteId = it.id }
            id != null -> saved.updateNoteText(id, text)
            else -> return
        }
        tooLong = result == null
        if (result != null) lastSaved = text
    }

    LaunchedEffect(text, loaded) {
        if (loaded) {
            delay(NOTE_SAVE_DELAY_MS)
            persist()
        }
    }

    fun leave() {
        scope.launch {
            persist()
            onBack()
        }
    }
    BackHandler { leave() }

    val context = LocalContext.current
    val reader = remember { ReadAloud(context) { _, _ -> } }
    DisposableEffect(Unit) { onDispose { reader.shutdown() } }
    val readState by reader.state.collectAsState()
    val reading = readState is ReadAloudState.Speaking || readState == ReadAloudState.Starting

    val current = item
    val menu: (@Composable (dismiss: () -> Unit) -> Unit)? = if (current != null) {
        rememberCommonItemMenu(current, saved, "this note", onBack) { dismiss ->
            if (reading) {
                DropdownMenuItem(text = { Text("Stop reading") }, onClick = { dismiss(); reader.stop() })
            } else if (text.isNotBlank()) {
                DropdownMenuItem(text = { Text("Read aloud") }, onClick = { dismiss(); reader.play(text, 0) })
            }
        }
    } else {
        null
    }
    val bytes = text.toByteArray(Charsets.UTF_8).size

    ScreenFrame(title = current?.name ?: "New note", onBack = ::leave, menu = menu) {
        Column(modifier = Modifier.fillMaxSize().imePadding().navigationBarsPadding()) {
            TextField(
                value = text,
                onValueChange = { text = it },
                placeholder = { Text("Write a note", color = LocalYankColors.current.text2) },
                colors = TextFieldDefaults.colors(
                    focusedContainerColor = Color.Transparent,
                    unfocusedContainerColor = Color.Transparent,
                    focusedIndicatorColor = Color.Transparent,
                    unfocusedIndicatorColor = Color.Transparent,
                ),
                modifier = Modifier.weight(1f).fillMaxWidth(),
            )
            (readState as? ReadAloudState.Failed)?.let {
                Text(it.message, fontSize = YankType.meta, color = LocalYankColors.current.bad, modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s2))
            }
            if (tooLong || bytes > NOTE_SIZE_WARNING_BYTES) {
                Text(
                    text = if (tooLong) "This note is too long to save. Shorten it." else "This note is nearly at its size limit.",
                    fontSize = YankType.meta,
                    color = LocalYankColors.current.bad,
                    modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s2),
                )
            }
        }
    }
}

// Pages

@Composable
private fun PageScreen(item: SavedItemEntity, saved: SavedRepository, syncEngine: SyncEngine, onBack: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val record = item.record()
    var body by remember(item.id) { mutableStateOf<String?>(null) }
    var message by remember(item.id) { mutableStateOf<String?>(null) }
    var busy by remember(item.id) { mutableStateOf(false) }
    val address = record?.address
    var spoken by remember(item.id) { mutableIntStateOf(record?.readIndex ?: 0) }
    val reader = remember(item.id) {
        ReadAloud(context) { index, total ->
            spoken = index
            if (index >= total) scope.launch { saved.setReadIndex(item.id, index) }
        }
    }
    DisposableEffect(item.id) { onDispose { reader.shutdown() } }
    val readState by reader.state.collectAsState()
    val reading = readState is ReadAloudState.Speaking || readState == ReadAloudState.Starting
    val sentenceCount = remember(body) { body?.let { ReadAloud.split(it).size } ?: 0 }
    val provider = (context.applicationContext as YankApplication).aiProvider
    val providerConfig by provider.config.collectAsState()
    val ai = remember(provider) { LibraryAi(provider) }
    var sendApproved by remember(item.id) { mutableStateOf(false) }
    var confirming by remember(item.id) { mutableStateOf<AiAction?>(null) }
    var working by remember(item.id) { mutableStateOf<AiAction?>(null) }
    var asking by remember(item.id) { mutableStateOf(false) }
    var question by remember(item.id) { mutableStateOf("") }
    var summary by remember(item.id) { mutableStateOf<String?>(null) }
    var answer by remember(item.id) { mutableStateOf<String?>(null) }
    var aiProblem by remember(item.id) { mutableStateOf<String?>(null) }

    fun leave() {
        reader.stop()
        scope.launch {
            if (spoken != (record?.readIndex ?: 0)) saved.setReadIndex(item.id, spoken)
            onBack()
        }
    }
    BackHandler { leave() }

    LaunchedEffect(item.id, item.updatedAtMs) { body = saved.pageText(item.id) }

    fun runAi(action: AiAction, text: String) {
        working = action
        aiProblem = null
        scope.launch {
            try {
                when (action) {
                    AiAction.SUMMARISE -> summary = ai.summarise(text)
                    AiAction.ASK -> answer = ai.answer(text, question.trim())
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: AiProviderException) {
                aiProblem = error.message
            } catch (error: Exception) {
                Log.w(TAG, "The provider could not do that: ${error.message}")
                aiProblem = "The provider could not do that."
            } finally {
                working = null
            }
        }
    }

    /** Runs [action] on [text], after the person has said once for this page that it may leave the phone. */
    fun requestAi(action: AiAction, text: String) {
        if (sendApproved) runAi(action, text) else confirming = action
    }

    fun fetchFromServer() {
        scope.launch {
            busy = true
            message = null
            try {
                syncEngine.downloadSavedFile(item.id, SavedRecord.FILE_TEXT)
                body = saved.pageText(item.id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not fetch the page text: ${error.message}")
                message = "Could not get the text. Check your connection."
            } finally {
                busy = false
            }
        }
    }

    fun refresh() {
        val url = address ?: return
        scope.launch {
            busy = true
            message = null
            val page = PageFetcher.fetch(url)
            if (page == null || page.text.isBlank()) {
                message = "Could not read this page."
            } else {
                saved.savePage(url, page.title.ifBlank { item.name }, page.text)
            }
            busy = false
        }
    }

    val menu = rememberCommonItemMenu(item, saved, "this page", onBack) { dismiss ->
        DropdownMenuItem(text = { Text("Fetch the page again") }, onClick = { dismiss(); refresh() })
        body?.let { text ->
            if (spoken in 1 until sentenceCount) DropdownMenuItem(text = { Text("Read from the start") }, onClick = { dismiss(); spoken = 0; reader.play(text, 0) })
            DropdownMenuItem(text = { Text("Copy the text") }, onClick = { dismiss(); copyText(context, text) })
        }
        address?.let { url -> DropdownMenuItem(text = { Text("Share the link") }, onClick = { dismiss(); shareText(context, url) }) }
    }

    val text = body
    val canUseAi = providerConfig.isReady && !text.isNullOrBlank()
    ScreenFrame(title = item.name, onBack = ::leave, menu = menu) {
        Column(modifier = Modifier.fillMaxSize()) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = YankSpace.s4),
            ) {
                record?.title?.takeIf { it.isNotBlank() }?.let {
                    Text(it, fontSize = YankType.title, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = YankSpace.s3))
                }
                address?.let { url ->
                    Text(
                        text = url,
                        fontSize = YankType.meta,
                        color = LocalYankColors.current.accentText,
                        textDecoration = TextDecoration.Underline,
                        modifier = Modifier.padding(vertical = YankSpace.s2).clickable { openAddress(context, url) },
                    )
                }
                summary?.let {
                    SectionLabel("Summary")
                    SelectionContainer { Text(it, fontSize = YankType.body) }
                }
                answer?.let {
                    SectionLabel("Answer")
                    SelectionContainer { Text(it, fontSize = YankType.body) }
                }
                aiProblem?.let { Text(it, fontSize = YankType.meta, color = LocalYankColors.current.bad, modifier = Modifier.padding(top = YankSpace.s2)) }
                when {
                    text != null -> SelectionContainer {
                        Text(text = text, fontSize = YankType.body, lineHeight = YankType.body * LINE_HEIGHT_FACTOR)
                    }
                    record?.hasText == true -> {
                        Text("The text of this page is on your server, not on this phone yet.", color = LocalYankColors.current.text2)
                        ActionRow((if (busy) "Getting it…" else "Get the text") to { if (!busy) fetchFromServer() })
                    }
                    else -> {
                        Text("Only the link is saved.", color = LocalYankColors.current.text2)
                        ActionRow((if (busy) "Reading…" else "Read the page now") to { if (!busy) refresh() })
                    }
                }
                message?.let { Text(it, fontSize = YankType.meta, color = LocalYankColors.current.bad, modifier = Modifier.padding(top = YankSpace.s3)) }
                Spacer(modifier = Modifier.height(YankSpace.s6))
            }
            if (!text.isNullOrBlank()) {
                ReaderFooter(
                    resumes = spoken in 1 until sentenceCount && !reading,
                    reading = reading,
                    failure = (readState as? ReadAloudState.Failed)?.message,
                    canUseAi = canUseAi,
                    working = working,
                    onReadAloud = { if (reading) reader.stop() else reader.play(text, spoken) },
                    onSummarise = { requestAi(AiAction.SUMMARISE, text) },
                    onAsk = { asking = true },
                )
            }
        }
    }
    val host = providerConfig.endpoint?.host
    if (asking) {
        AlertDialog(
            onDismissRequest = { asking = false },
            title = { Text("Ask about this") },
            text = { YankField(label = "Question", value = question, onValueChange = { question = it }) },
            confirmButton = {
                TextButton(
                    enabled = question.isNotBlank() && !text.isNullOrBlank(),
                    onClick = {
                        asking = false
                        text?.let { requestAi(AiAction.ASK, it) }
                    },
                ) { Text("Ask") }
            },
            dismissButton = { TextButton(onClick = { asking = false }) { Text("Cancel") } },
        )
    }
    val pending = confirming
    if (pending != null && host != null) {
        AlertDialog(
            onDismissRequest = { confirming = null },
            title = { Text("Send to $host?") },
            text = { Text("“${item.name}” leaves this phone and goes to $host.") },
            confirmButton = {
                TextButton(onClick = {
                    confirming = null
                    sendApproved = true
                    text?.let { runAi(pending, it) }
                }) { Text("Send") }
            },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text("Cancel") } },
        )
    }
}

private enum class AiAction { SUMMARISE, ASK }

/** The reader's footer: Read aloud as the main button, and Summarise and Ask when the person has a provider. */
@Composable
private fun ReaderFooter(
    resumes: Boolean,
    reading: Boolean,
    failure: String?,
    canUseAi: Boolean,
    working: AiAction?,
    onReadAloud: () -> Unit,
    onSummarise: () -> Unit,
    onAsk: () -> Unit,
) {
    val colors = LocalYankColors.current
    Column(
        modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = YankSpace.s4, vertical = YankSpace.s3),
        verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
    ) {
        failure?.let { Text(it, fontSize = YankType.meta, color = colors.bad) }
        if (resumes) Text("Opens where you left off", fontSize = YankType.meta, color = colors.text2)
        Row(horizontalArrangement = Arrangement.spacedBy(YankSpace.s2), verticalAlignment = Alignment.CenterVertically) {
            Button(onClick = onReadAloud) {
                Icon(
                    imageVector = if (reading) Icons.Outlined.Stop else Icons.AutoMirrored.Outlined.VolumeUp,
                    contentDescription = null,
                    modifier = Modifier.size(FOOTER_ICON),
                )
                Spacer(modifier = Modifier.width(YankSpace.s2))
                Text(if (reading) "Stop" else "Read aloud")
            }
            if (canUseAi) {
                TextButton(onClick = onSummarise, enabled = working == null) {
                    Text(if (working == AiAction.SUMMARISE) "Summarising…" else "Summarise", color = colors.accentText)
                }
                TextButton(onClick = onAsk, enabled = working == null) {
                    Text(if (working == AiAction.ASK) "Asking…" else "Ask", color = colors.accentText)
                }
            }
        }
    }
}

private const val LINE_HEIGHT_FACTOR = 1.45f

private fun openAddress(context: Context, address: String) {
    if (!SavedRecord.isWebAddress(address)) {
        Log.w(TAG, "A saved address that is not a web page was not opened")
        return
    }
    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(address)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        .onFailure { Log.w(TAG, "No app opens $address: ${it.message}") }
}

// Files

@Composable
private fun FileScreen(item: SavedItemEntity, saved: SavedRepository, syncEngine: SyncEngine, onBack: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val record = item.record()
    var busy by remember(item.id) { mutableStateOf(false) }
    var message by remember(item.id) { mutableStateOf<String?>(null) }
    var onPhone by remember(item.id, item.updatedAtMs) { mutableStateOf(saved.files.exists(item.id, SavedRecord.FILE_CONTENT)) }

    fun fetch() {
        scope.launch {
            busy = true
            message = null
            try {
                syncEngine.downloadSavedFile(item.id, SavedRecord.FILE_CONTENT)
                onPhone = saved.files.exists(item.id, SavedRecord.FILE_CONTENT)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not fetch the file: ${error.message}")
                message = "Could not get the file. Try again when you are online."
            } finally {
                busy = false
            }
        }
    }

    fun send(action: String) {
        val file = saved.files.fileFor(item.id, SavedRecord.FILE_CONTENT)
        val type = record?.mimeType?.takeIf { it.isNotBlank() } ?: MIME_ANY
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = if (action == Intent.ACTION_VIEW) {
            Intent(Intent.ACTION_VIEW).setDataAndType(uri, type)
        } else {
            Intent.createChooser(Intent(Intent.ACTION_SEND).setType(type).putExtra(Intent.EXTRA_STREAM, uri), null)
        }
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        runCatching { context.startActivity(intent) }.onFailure {
            Log.w(TAG, "No app can handle the file: ${it.message}")
            message = "No app on this phone opens this file."
        }
    }

    val menu = rememberCommonItemMenu(item, saved, "this file", onBack) { dismiss ->
        if (record?.isKept == false) {
            DropdownMenuItem(
                text = { Text("Keep this file") },
                onClick = { dismiss(); scope.launch { saved.keepFile(item.id) } },
            )
        }
    }

    ScreenFrame(title = item.name, onBack = onBack, menu = menu) {
        Column(
            modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).navigationBarsPadding().padding(horizontal = YankSpace.s4),
        ) {
            val colors = LocalYankColors.current
            Text(record?.fileName ?: item.name, fontSize = YankType.title, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(top = YankSpace.s3))
            record?.size?.let {
                Text(Formatter.formatShortFileSize(context, it), fontSize = YankType.meta, color = colors.text2)
            }
            record?.mimeType?.takeIf { it.isNotBlank() }?.let { Text(it, fontSize = YankType.meta, color = colors.text2) }
            Text(
                text = if (record?.isKept == true) "Saved on your devices" else "A file clip. It goes when old clips go.",
                fontSize = YankType.meta,
                color = colors.text2,
                modifier = Modifier.padding(top = YankSpace.s2),
            )
            if (onPhone) {
                ActionRow("Open" to { send(Intent.ACTION_VIEW) }, "Share" to { send(Intent.ACTION_SEND) })
            } else {
                Text(
                    "This file is on your server, not on this phone yet.",
                    color = colors.text2,
                    modifier = Modifier.padding(top = YankSpace.s3),
                )
                ActionRow((if (busy) "Getting it…" else "Get the file") to { if (!busy) fetch() })
            }
            message?.let { Text(it, fontSize = YankType.meta, color = colors.bad, modifier = Modifier.padding(top = YankSpace.s3)) }
        }
    }
}

// Meetings

@Composable
private fun MeetingScreen(item: SavedItemEntity, saved: SavedRepository, syncEngine: SyncEngine, onBack: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val record = item.record()
    var transcript by remember(item.id) { mutableStateOf<String?>(null) }
    var showTranscript by remember(item.id) { mutableStateOf(false) }
    var busy by remember(item.id) { mutableStateOf(false) }
    var message by remember(item.id) { mutableStateOf<String?>(null) }
    val meetings = (context.applicationContext as YankApplication).meetings
    var audioOnPhone by remember(item.id) { mutableStateOf(meetings.audioOf(item.id) != null) }
    var confirmAudioDelete by remember(item.id) { mutableStateOf(false) }

    fun loadTranscript() {
        scope.launch {
            busy = true
            message = null
            try {
                if (!saved.files.exists(item.id, SavedRecord.FILE_TRANSCRIPT)) {
                    syncEngine.downloadSavedFile(item.id, SavedRecord.FILE_TRANSCRIPT)
                }
                val file = saved.files.fileFor(item.id, SavedRecord.FILE_TRANSCRIPT)
                transcript = file.takeIf { it.isFile }?.readText(Charsets.UTF_8)
                    ?.let { MeetingTranscript.readable(it, record?.speakers.orEmpty()) }
                showTranscript = transcript != null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(TAG, "Could not read the transcript: ${error.message}")
                message = "Could not get the transcript."
            } finally {
                busy = false
            }
        }
    }

    val menu = rememberCommonItemMenu(item, saved, "this meeting", onBack) { dismiss ->
        DropdownMenuItem(text = { Text("Copy the summary") }, onClick = { dismiss(); copyText(context, meetingText(record)) })
        DropdownMenuItem(text = { Text("Share the summary") }, onClick = { dismiss(); shareText(context, meetingText(record)) })
    }

    ScreenFrame(title = item.name, onBack = onBack, menu = menu) {
        Column(
            modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).navigationBarsPadding().padding(horizontal = YankSpace.s4),
        ) {
            val colors = LocalYankColors.current
            record?.startedAtMs?.let {
                Text(timeLabel(context, it), fontSize = YankType.meta, color = colors.text2, modifier = Modifier.padding(top = YankSpace.s3))
            }
            record?.speakers?.takeIf { it.isNotEmpty() }?.let { speakers ->
                Text(speakers.joinToString(", ") { it.name }, fontSize = YankType.meta, color = colors.text2)
            }
            if (record != null && record.summary.isNotBlank()) {
                SectionLabel("Summary")
                SelectionContainer { Text(record.summary, fontSize = YankType.body) }
            }
            if (record != null && record.decisions.isNotEmpty()) {
                SectionLabel("Decisions")
                for (decision in record.decisions) Text("• $decision", fontSize = YankType.body, modifier = Modifier.padding(vertical = 2.dp))
            }
            if (record != null && record.todos.isNotEmpty()) {
                SectionLabel("To-dos")
                for (todo in record.todos) {
                    Row(
                        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Checkbox(
                            checked = todo.done,
                            onCheckedChange = { done -> scope.launch { saved.setTodoDone(item.id, todo.id, done) } },
                        )
                        Text(todo.text, fontSize = YankType.body, modifier = Modifier.weight(1f))
                        todoMeta(todo)?.let { meta ->
                            Text(meta, fontSize = YankType.meta, color = colors.text2, modifier = Modifier.padding(start = YankSpace.s2))
                        }
                    }
                }
            }
            if (record?.hasTranscript == true) {
                if (showTranscript && transcript != null) {
                    SectionLabel("Transcript")
                    SelectionContainer { Text(transcript.orEmpty(), fontSize = YankType.body) }
                } else {
                    ActionRow((if (busy) "Getting it…" else "Show transcript") to { if (!busy) loadTranscript() })
                }
            }
            if (audioOnPhone) {
                SectionLabel("Recording")
                Text("The audio is on this phone only.", fontSize = YankType.meta, color = colors.text2)
                ActionRow("Delete the audio" to { confirmAudioDelete = true })
            }
            message?.let { Text(it, fontSize = YankType.meta, color = colors.bad, modifier = Modifier.padding(top = YankSpace.s3)) }
            Spacer(modifier = Modifier.height(YankSpace.s6))
        }
    }
    if (confirmAudioDelete) {
        AlertDialog(
            onDismissRequest = { confirmAudioDelete = false },
            title = { Text("Delete the audio?") },
            text = { Text("The transcript stays. The recording cannot be brought back.") },
            confirmButton = {
                TextButton(onClick = {
                    confirmAudioDelete = false
                    meetings.deleteAudio(item.id)
                    audioOnPhone = false
                }) { Text("Delete") }
            },
            dismissButton = { TextButton(onClick = { confirmAudioDelete = false }) { Text("Cancel") } },
        )
    }
}

/** Who a to-do belongs to and the weekday it is due, as "You · Fri"; null when it has neither. */
private fun todoMeta(todo: SavedTodo): String? {
    val day = todo.due?.let { SimpleDateFormat(WEEKDAY_PATTERN, Locale.getDefault()).format(Date(it)) }
    return listOfNotNull(todo.owner?.takeIf { it.isNotBlank() }, day).joinToString(" · ").ifEmpty { null }
}

private const val WEEKDAY_PATTERN = "EEE"

private fun meetingText(record: SavedRecord?): String = buildString {
    if (record == null) return@buildString
    append(record.name)
    if (record.summary.isNotBlank()) append("\n\n").append(record.summary)
    if (record.decisions.isNotEmpty()) {
        append("\n\nDecisions")
        record.decisions.forEach { append("\n- ").append(it) }
    }
    if (record.todos.isNotEmpty()) {
        append("\n\nTo-dos")
        record.todos.forEach { append("\n- [").append(if (it.done) "x" else " ").append("] ").append(it.text) }
    }
}
