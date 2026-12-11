// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.clips

import android.content.ClipboardManager
import android.content.Context
import android.util.Log
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.BookmarkBorder
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Groups
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Public
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.ScaffoldDefaults
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import com.thepatientzero.yank.R
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.ClipSaveResult
import com.thepatientzero.yank.data.ClipTimeGroup
import com.thepatientzero.yank.data.PendingDeleteController
import com.thepatientzero.yank.data.QuicklinkEntity
import com.thepatientzero.yank.data.SavedContent
import com.thepatientzero.yank.data.SavedItemEntity
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SavedRowWords
import com.thepatientzero.yank.data.SnippetEntity
import com.thepatientzero.yank.data.SnippetTemplate
import com.thepatientzero.yank.data.snippetKeywordLabel
import com.thepatientzero.yank.digest.DigestCard
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.CLIP_MARK_SIZE
import com.thepatientzero.yank.ui.components.ClipGlyph
import com.thepatientzero.yank.ui.components.ClipPreview
import com.thepatientzero.yank.ui.components.SectionLabel
import com.thepatientzero.yank.ui.components.YankAppTile
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankButtonStyle
import com.thepatientzero.yank.ui.components.YankGroundIconButton
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankSegmented
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.devices.formatShortDate
import com.thepatientzero.yank.ui.digest.DigestCardBanner
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import com.thepatientzero.yank.ui.theme.yankCardShadow
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val CLIPS_TAG = "YankClipsScreen"
private const val TOAST_DURATION_MS = 1500L
private const val QUERY_BLANK = "{query}"
private const val SAVED_ACTION_ROWS = 2
private const val SAVED_ACTION_ROWS_WITH_ASK = 3
private val SEARCH_HEIGHT = 48.dp
private val SEARCH_ICON = 20.dp
private val SEARCH_PADDING = 18.dp
private val LATEST_PADDING_V = 14.dp
private val GROUP_LABEL_INSET = 22.dp
private val GROUP_GAP = 14.dp
private val ROW_META_WIDTH = 148.dp
private val STATUS_MIN_HEIGHT = 40.dp
private val STATUS_DOT = 8.dp
private val SKELETON_WIDTHS = listOf(260.dp, 200.dp, 300.dp)
private val SKELETON_BAR = 10.dp
private val SKELETON_MARK_CORNER = 4.dp
private const val RECENT_TAB = 0
private const val SAVED_TAB = 1
private val TAB_LABELS = listOf("Recent", "Saved")

private data class FileSearchHits(val needle: String, val ids: Set<String>)

private sealed interface RecentRow {
    data class Header(val group: ClipTimeGroup) : RecentRow
    data class Item(val clip: ClipEntity, val first: Boolean, val last: Boolean) : RecentRow
}

private sealed interface SavedRow {
    val key: String
    val title: String

    data class Snippet(val snippet: SnippetEntity) : SavedRow {
        override val key: String = "snippet_${snippet.id}"
        override val title: String = snippet.name.ifBlank { snippet.text.lineSequence().firstOrNull().orEmpty() }
    }

    data class Link(val link: QuicklinkEntity) : SavedRow {
        override val key: String = "link_${link.id}"
        override val title: String = link.name.ifBlank { link.address }
    }

    data class Pinned(val clip: ClipEntity) : SavedRow {
        override val key: String = "clip_${clip.id}"
        override val title: String = ClipRepository.displayTitle(clip)
    }

    /** A note, page, meeting or file of the library. */
    data class Library(val item: SavedItemEntity) : SavedRow {
        override val key: String = "saved_${item.id}"
        override val title: String = item.name.ifBlank { item.address.orEmpty() }
    }
}

private fun libraryIcon(item: SavedItemEntity) = when (item.kind) {
    SavedRecord.KIND_PAGE -> Icons.Outlined.Public
    SavedRecord.KIND_MEETING -> Icons.Outlined.Groups
    SavedRecord.KIND_FILE -> Icons.AutoMirrored.Outlined.InsertDriveFile
    SavedRecord.KIND_VOICE -> Icons.Outlined.Mic
    else -> Icons.Outlined.Description
}

private fun libraryMatches(item: SavedItemEntity, needle: String): Boolean =
    item.name.lowercase().contains(needle) ||
        item.group?.lowercase()?.contains(needle) == true ||
        item.keyword?.lowercase()?.contains(needle) == true ||
        item.address?.lowercase()?.contains(needle) == true ||
        item.record()?.let { it.voiceTranscript?.lowercase()?.contains(needle) == true || it.summary.lowercase().contains(needle) } == true

private fun readClipboardText(context: Context): String {
    val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return ""
    val primary = manager.primaryClip ?: return ""
    if (primary.itemCount == 0) return ""
    return primary.getItemAt(0).coerceToText(context)?.toString().orEmpty()
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun ClipsScreen(
    clips: List<ClipEntity>?,
    snippets: List<SnippetEntity>,
    quicklinks: List<QuicklinkEntity>,
    savedItems: List<SavedItemEntity>,
    capturePaused: Boolean,
    appLockEnabled: Boolean,
    captureError: String?,
    onResumeCapture: () -> Unit,
    onDismissCaptureError: () -> Unit,
    repository: ClipRepository,
    pendingDeleteController: PendingDeleteController,
    syncEngine: SyncEngine,
    syncState: SyncUiState,
    appLockManager: AppLockManager,
    onOpenSettings: () -> Unit,
    onOpenSaved: (String) -> Unit,
    onNewNote: () -> Unit,
    onNewVoice: () -> Unit,
    onAskLibrary: (() -> Unit)?,
    digestCard: DigestCard?,
    onOpenDigest: () -> Unit,
    onDismissDigest: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val reduceMotion = LocalReduceMotion.current

    val liveClips = clips.orEmpty()

    var tab by rememberSaveable { mutableIntStateOf(RECENT_TAB) }
    var query by rememberSaveable { mutableStateOf("") }
    var actionsClip by remember { mutableStateOf<ClipEntity?>(null) }
    var fullImageClip by remember { mutableStateOf<ClipEntity?>(null) }
    var editingClip by remember { mutableStateOf<ClipEntity?>(null) }
    var savingClip by remember { mutableStateOf<ClipEntity?>(null) }
    var saveProblem by remember { mutableStateOf<String?>(null) }
    var removingSaved by remember { mutableStateOf<SavedRow?>(null) }
    var editingInitialText by remember { mutableStateOf("") }
    var dismissedSyncError by remember { mutableStateOf<String?>(null) }

    var toastVisible by remember { mutableStateOf(false) }
    var toastLabel by remember { mutableStateOf("Copied") }
    var toastIsError by remember { mutableStateOf(false) }
    var toastNonce by remember { mutableIntStateOf(0) }

    val snackbarHostState = remember { SnackbarHostState() }
    var lastDeletedTitle by remember { mutableStateOf("") }
    val pendingDeleteBatch by pendingDeleteController.batch.collectAsState()

    LaunchedEffect(toastNonce) {
        if (toastNonce > 0) {
            toastVisible = true
            delay(TOAST_DURATION_MS)
            toastVisible = false
        }
    }

    fun showToast(label: String, isError: Boolean = false) {
        toastLabel = label
        toastIsError = isError
        toastNonce += 1
    }

    fun restorePendingDeletes() {
        scope.launch {
            try {
                val restored = pendingDeleteController.undo()
                if (restored > 0) {
                    performYankHaptic(view, YankHaptic.CONFIRM)
                    showToast(if (restored == 1) "Clip restored" else "$restored clips restored")
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not restore deleted clips: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not restore clips", isError = true)
            }
        }
    }

    LaunchedEffect(pendingDeleteBatch.generation) {
        snackbarHostState.currentSnackbarData?.dismiss()
        val count = pendingDeleteBatch.ids.size
        if (count == 0 || pendingDeleteBatch.commitFailed) return@LaunchedEffect
        val result = snackbarHostState.showSnackbar(
            message = if (count == 1) "Deleted “$lastDeletedTitle”" else "$count clips deleted",
            actionLabel = "Undo",
            duration = SnackbarDuration.Indefinite,
        )
        if (result == SnackbarResult.ActionPerformed) {
            restorePendingDeletes()
        }
    }

    fun copyClip(clip: ClipEntity) {
        scope.launch {
            if (ClipboardCapture.copyToClipboard(context, repository, clip)) {
                performYankHaptic(view, YankHaptic.CONFIRM)
                showToast("Copied")
            } else {
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not copy clip", isError = true)
            }
        }
    }

    fun copySaved(template: SnippetTemplate) {
        scope.launch {
            val clipboard = if (template.usesClipboard) readClipboardText(context) else ""
            val text = template.expand(clipboard = clipboard).fullText
            if (ClipboardCapture.copyPlainText(context, repository, text)) {
                performYankHaptic(view, YankHaptic.CONFIRM)
                showToast("Copied")
            } else {
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not copy", isError = true)
            }
        }
    }

    fun deleteClip(clip: ClipEntity) {
        scope.launch {
            try {
                lastDeletedTitle = ClipRepository.displayTitle(clip)
                if (pendingDeleteController.stageDelete(setOf(clip.id)) > 0) {
                    performYankHaptic(view, YankHaptic.TAP)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not delete clip: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not delete clip", isError = true)
            }
        }
    }

    fun removeFromSaved(clip: ClipEntity) {
        scope.launch {
            repository.togglePin(clip.id)
            syncEngine.requestBackgroundSync()
            performYankHaptic(view, YankHaptic.TAP)
            showToast("Removed from Saved")
        }
    }

    fun saveClip(clip: ClipEntity, name: String, keyword: String) {
        scope.launch {
            val problem = try {
                repository.saveClipToSaved(clip.id, name, keyword)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not save clip: ${error.message}", error)
                "Could not save clip."
            }
            saveProblem = problem
            if (problem != null) {
                performYankHaptic(view, YankHaptic.REJECT)
                return@launch
            }
            savingClip = null
            syncEngine.requestBackgroundSync()
            performYankHaptic(view, YankHaptic.CONFIRM)
            showToast("Saved")
        }
    }

    fun saveClipNow(clip: ClipEntity) {
        scope.launch {
            val result = try {
                repository.saveClip(clip.id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not save clip: ${error.message}", error)
                ClipSaveResult.Failed("Could not save clip.")
            }
            when (result) {
                is ClipSaveResult.Saved -> {
                    syncEngine.requestBackgroundSync()
                    performYankHaptic(view, YankHaptic.CONFIRM)
                    showToast(if (result.alreadySaved) "Already in Saved" else "Saved")
                    result.readPage?.let { address ->
                        (context.applicationContext as YankApplication).applicationScope.launch {
                            if (repository.saved.readPage(address, null)) syncEngine.requestBackgroundSync()
                        }
                    }
                }
                is ClipSaveResult.Failed -> {
                    performYankHaptic(view, YankHaptic.REJECT)
                    showToast(result.message, isError = true)
                }
            }
        }
    }

    fun removeSavedItem(row: SavedRow) {
        scope.launch {
            try {
                when (row) {
                    is SavedRow.Snippet -> repository.removeSnippet(row.snippet.id)
                    is SavedRow.Link -> repository.removeQuicklink(row.link.id)
                    is SavedRow.Pinned -> repository.togglePin(row.clip.id)
                    is SavedRow.Library -> repository.saved.delete(row.item.id)
                }
                syncEngine.requestBackgroundSync()
                performYankHaptic(view, YankHaptic.TAP)
                showToast("Removed from Saved")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not remove from Saved: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not remove from Saved", isError = true)
            }
        }
    }

    fun createShareLink(clip: ClipEntity) {
        if (appLockManager.refreshLockState()) return
        val lockGeneration = appLockManager.currentLockGeneration()
        val isAuthorized = {
            !appLockManager.refreshLockState() && appLockManager.currentLockGeneration() == lockGeneration
        }
        scope.launch {
            try {
                val link = syncEngine.createShareLink(clip, shouldContinue = isAuthorized)
                if (!isAuthorized()) {
                    syncEngine.deleteShareLink(link)
                    return@launch
                }
                if (ClipboardCapture.copyPlainText(context, repository, link.url)) {
                    performYankHaptic(view, YankHaptic.CONFIRM)
                    showToast("Link copied · opens once, expires ${formatShortDate(link.expiresAtSeconds)}")
                } else {
                    syncEngine.deleteShareLink(link)
                    performYankHaptic(view, YankHaptic.REJECT)
                    showToast("Could not copy the link", isError = true)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(CLIPS_TAG, "Could not create share link: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                showToast(error.message ?: "Could not create link", isError = true)
            }
        }
    }

    var fileHits by remember { mutableStateOf(FileSearchHits(needle = "", ids = emptySet())) }
    LaunchedEffect(liveClips, query) {
        val needle = query.trim().lowercase()
        if (needle.isEmpty()) {
            fileHits = FileSearchHits(needle = "", ids = emptySet())
            return@LaunchedEffect
        }
        val hits = withContext(Dispatchers.IO) {
            buildSet {
                for (clip in liveClips) {
                    if (clip.textFilename == null) continue
                    if (clip.textContent?.lowercase()?.contains(needle) == true) continue
                    if (clip.sourceApp?.lowercase()?.contains(needle) == true) continue
                    if (repository.textFileContains(clip, needle)) add(clip.id)
                }
            }
        }
        fileHits = FileSearchHits(needle = needle, ids = hits)
    }

    val needle = query.trim().lowercase()
    val filteredClips = remember(liveClips, needle, fileHits) {
        if (needle.isEmpty()) {
            liveClips
        } else {
            val fileIds = if (fileHits.needle == needle) fileHits.ids else emptySet()
            liveClips.filter { clip ->
                (clip.textContent?.lowercase()?.contains(needle) == true) ||
                    (clip.sourceApp?.lowercase()?.contains(needle) == true) ||
                    clip.id in fileIds
            }
        }
    }

    val latestIncoming = remember(liveClips, needle) {
        liveClips.firstOrNull()?.takeIf {
            needle.isEmpty() && it.deviceOrigin.isNotBlank() && it.deviceOrigin != repository.deviceName
        }
    }

    val recentRows = remember(filteredClips, latestIncoming) {
        val grouped = linkedMapOf<ClipTimeGroup, MutableList<ClipEntity>>()
        for (group in ClipTimeGroup.entries) grouped[group] = mutableListOf()
        for (clip in filteredClips) {
            if (clip.id == latestIncoming?.id) continue
            grouped[ClipRepository.timeGroupFor(clip)]?.add(clip)
        }
        buildList {
            for ((group, items) in grouped) {
                if (items.isEmpty()) continue
                add(RecentRow.Header(group))
                items.forEachIndexed { index, clip ->
                    add(RecentRow.Item(clip, first = index == 0, last = index == items.lastIndex))
                }
            }
        }
    }
    val recentLeadingItems = (if (digestCard != null) 1 else 0) + (if (latestIncoming != null) 1 else 0)
    val recentCardRanges = remember(recentRows, recentLeadingItems) {
        val headers = recentRows.indices.filter { recentRows[it] is RecentRow.Header }
        (headers + recentRows.size).zipWithNext { start, end ->
            (start + recentLeadingItems + 1) until (end + recentLeadingItems)
        }
    }

    val savedRows = remember(liveClips, snippets, quicklinks, savedItems, needle) {
        val fromSnippets: List<SavedRow> = snippets.map { SavedRow.Snippet(it) }
        val fromLinks: List<SavedRow> = quicklinks.map { SavedRow.Link(it) }
        val fromClips: List<SavedRow> = liveClips.filter { it.isPinned }.map { SavedRow.Pinned(it) }
        val fromLibrary: List<SavedRow> = savedItems.filter { it.kind in SavedRecord.KINDS && (it.kind != SavedRecord.KIND_FILE || it.kept) }.map { SavedRow.Library(it) }
        (fromSnippets + fromLinks + fromClips + fromLibrary)
            .filter { row ->
                needle.isEmpty() || when (row) {
                    is SavedRow.Snippet ->
                        row.title.lowercase().contains(needle) ||
                            row.snippet.text.lowercase().contains(needle) ||
                            row.snippet.keyword?.lowercase()?.contains(needle) == true ||
                            row.snippet.group?.lowercase()?.contains(needle) == true
                    is SavedRow.Link ->
                        row.title.lowercase().contains(needle) ||
                            row.link.address.lowercase().contains(needle) ||
                            row.link.keyword?.lowercase()?.contains(needle) == true ||
                            row.link.group?.lowercase()?.contains(needle) == true
                    is SavedRow.Pinned -> row.title.lowercase().contains(needle)
                    is SavedRow.Library -> libraryMatches(row.item, needle)
                }
            }
            .sortedBy { it.title.lowercase() }
    }

    val visibleSyncError = syncState.errorMessage?.takeIf {
        syncState.connected && it != dismissedSyncError
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        contentWindowInsets = ScaffoldDefaults.contentWindowInsets.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom),
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .consumeWindowInsets(innerPadding)
                .imePadding(),
        ) {
            Column(modifier = Modifier.fillMaxSize()) {
                ClipsHeader(tab = tab, onSelect = { tab = it }, onOpenSettings = onOpenSettings)

                if (capturePaused) {
                    StatusRow(
                        message = "Paused. New copies are not kept.",
                        isProblem = false,
                        actionLabel = "Resume",
                        onAction = onResumeCapture,
                    )
                }
                if (captureError != null) {
                    StatusRow(
                        message = captureError,
                        isProblem = true,
                        actionLabel = "Dismiss",
                        onAction = onDismissCaptureError,
                    )
                }
                if (visibleSyncError != null) {
                    StatusRow(
                        message = visibleSyncError,
                        isProblem = true,
                        actionLabel = "Retry",
                        onAction = {
                            dismissedSyncError = null
                            scope.launch { syncEngine.syncNow() }
                        },
                        secondaryLabel = "Dismiss",
                        onSecondary = { dismissedSyncError = visibleSyncError },
                    )
                }
                if (pendingDeleteBatch.commitFailed && pendingDeleteBatch.ids.isNotEmpty()) {
                    StatusRow(
                        message = if (pendingDeleteBatch.ids.size == 1) {
                            "Could not delete clip. It stays hidden."
                        } else {
                            "Could not delete clips. They stay hidden."
                        },
                        isProblem = true,
                        actionLabel = "Retry",
                        onAction = { pendingDeleteController.retryCommit() },
                        secondaryLabel = "Undo",
                        onSecondary = { restorePendingDeletes() },
                    )
                }

                Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                    when {
                        clips == null -> LoadingRows()
                        tab == RECENT_TAB && recentRows.isEmpty() && latestIncoming == null ->
                            CenteredMessage(
                                if (needle.isNotEmpty()) {
                                    "No clips match “${query.trim()}”."
                                } else {
                                    "Copy something. It shows up here."
                                },
                            )
                        tab == SAVED_TAB && savedRows.isEmpty() && needle.isNotEmpty() ->
                            CenteredMessage(
                                "No saved items match “${query.trim()}”.",
                            )
                        tab == RECENT_TAB -> ClipCardList(cardRanges = recentCardRanges) {
                            if (digestCard != null) {
                                item(key = "digest") {
                                    DigestCardBanner(
                                        card = digestCard,
                                        onOpen = onOpenDigest,
                                        onDismiss = onDismissDigest,
                                        modifier = if (reduceMotion) Modifier else Modifier.animateItem(),
                                    )
                                }
                            }
                            if (latestIncoming != null) {
                                item(key = "latest") {
                                    LatestCard(
                                        clip = latestIncoming,
                                        meta = ClipRepository.metaFor(latestIncoming, repository.deviceName),
                                        onCopy = { copyClip(latestIncoming) },
                                        modifier = if (reduceMotion) Modifier else Modifier.animateItem(),
                                    )
                                }
                            }
                            itemsIndexed(
                                items = recentRows,
                                key = { _, row ->
                                    when (row) {
                                        is RecentRow.Header -> "header_${row.group.name}"
                                        is RecentRow.Item -> row.clip.id
                                    }
                                },
                            ) { _, row ->
                                val itemModifier = if (reduceMotion) Modifier else Modifier.animateItem()
                                when (row) {
                                    is RecentRow.Header -> GroupHeader(row.group.title, itemModifier)
                                    is RecentRow.Item -> SwipeableClipRow(
                                        clip = row.clip,
                                        meta = ClipRepository.metaFor(row.clip, repository.deviceName),
                                        showDivider = !row.last,
                                        repository = repository,
                                        onTap = { copyClip(row.clip) },
                                        onLongPress = {
                                            performYankHaptic(view, YankHaptic.LONG_PRESS)
                                            actionsClip = row.clip
                                        },
                                        onSave = { saveClipNow(row.clip) },
                                        onDelete = { deleteClip(row.clip) },
                                        modifier = itemModifier.listCardRow(row.first, row.last),
                                    )
                                }
                            }
                        }
                        else -> ClipCardList(cardRanges = listOf(0 until (if (onAskLibrary != null) SAVED_ACTION_ROWS_WITH_ASK else SAVED_ACTION_ROWS) + savedRows.size)) {
                            item(key = "new_note") {
                                YankRow(
                                    leading = { ClipGlyph(Icons.Outlined.Add) },
                                    title = "New note",
                                    titleMono = false,
                                    trailing = "",
                                    trailingMono = false,
                                    showDivider = true,
                                    onClick = onNewNote,
                                    onLongClick = null,
                                    modifier = (if (reduceMotion) Modifier else Modifier.animateItem())
                                        .listCardRow(first = true, last = false),
                                )
                            }
                            item(key = "new_voice") {
                                YankRow(
                                    leading = { ClipGlyph(Icons.Outlined.Mic) },
                                    title = "Voice memo",
                                    titleMono = false,
                                    trailing = "",
                                    trailingMono = false,
                                    showDivider = onAskLibrary != null || savedRows.isNotEmpty(),
                                    onClick = onNewVoice,
                                    onLongClick = null,
                                    modifier = (if (reduceMotion) Modifier else Modifier.animateItem())
                                        .listCardRow(first = false, last = onAskLibrary == null && savedRows.isEmpty()),
                                )
                            }
                            if (onAskLibrary != null) {
                                item(key = "ask_library") {
                                    YankRow(
                                        leading = { ClipGlyph(Icons.Outlined.Search) },
                                        title = "Ask your library",
                                        titleMono = false,
                                        trailing = "",
                                        trailingMono = false,
                                        showDivider = savedRows.isNotEmpty(),
                                        onClick = onAskLibrary,
                                        onLongClick = null,
                                        modifier = (if (reduceMotion) Modifier else Modifier.animateItem())
                                            .listCardRow(first = false, last = savedRows.isEmpty()),
                                    )
                                }
                            }
                            itemsIndexed(items = savedRows, key = { _, row -> row.key }) { index, row ->
                                val showDivider = index < savedRows.lastIndex
                                val itemModifier = (if (reduceMotion) Modifier else Modifier.animateItem())
                                    .listCardRow(first = false, last = !showDivider)
                                when (row) {
                                    is SavedRow.Snippet -> YankRow(
                                        leading = {
                                            ClipGlyph(
                                                if (row.snippet.text.contains(QUERY_BLANK)) {
                                                    Icons.Outlined.Public
                                                } else {
                                                    Icons.AutoMirrored.Outlined.Notes
                                                },
                                            )
                                        },
                                        title = row.title,
                                        titleMono = false,
                                        trailing = snippetKeywordLabel(row.snippet.keyword).orEmpty(),
                                        trailingMono = true,
                                        showDivider = showDivider,
                                        onClick = { copySaved(SnippetTemplate(row.snippet.text)) },
                                        onLongClick = {
                                            performYankHaptic(view, YankHaptic.LONG_PRESS)
                                            removingSaved = row
                                        },
                                        modifier = itemModifier,
                                    )
                                    is SavedRow.Link -> YankRow(
                                        leading = { ClipGlyph(Icons.Outlined.Public) },
                                        title = row.title,
                                        titleMono = false,
                                        trailing = snippetKeywordLabel(row.link.keyword).orEmpty(),
                                        trailingMono = true,
                                        showDivider = showDivider,
                                        onClick = { copySaved(SnippetTemplate(row.link.address, encodeQuery = true)) },
                                        onLongClick = {
                                            performYankHaptic(view, YankHaptic.LONG_PRESS)
                                            removingSaved = row
                                        },
                                        modifier = itemModifier,
                                    )
                                    is SavedRow.Library -> YankRow(
                                        leading = { ClipGlyph(libraryIcon(row.item)) },
                                        title = row.title,
                                        titleMono = false,
                                        // The words are not cached: "Not downloaded" depends on a file that can arrive without the record changing.
                                        trailing = remember(row.item) { row.item.record() }?.let { SavedRowWords.detail(context, it, repository.saved.files) }.orEmpty(),
                                        trailingMono = false,
                                        showDivider = showDivider,
                                        onClick = { onOpenSaved(row.item.id) },
                                        onLongClick = {
                                            performYankHaptic(view, YankHaptic.LONG_PRESS)
                                            removingSaved = row
                                        },
                                        modifier = itemModifier,
                                    )
                                    is SavedRow.Pinned -> YankRow(
                                        leading = { ClipPreview(clip = row.clip, repository = repository) },
                                        title = row.title,
                                        titleMono = ClipRepository.classify(row.clip).kind == ClipKind.CODE,
                                        trailing = "",
                                        trailingMono = false,
                                        showDivider = showDivider,
                                        onClick = { copyClip(row.clip) },
                                        onLongClick = {
                                            performYankHaptic(view, YankHaptic.LONG_PRESS)
                                            actionsClip = row.clip
                                        },
                                        modifier = itemModifier,
                                    )
                                }
                            }
                        }
                    }

                    YankToast(
                        visible = toastVisible,
                        label = toastLabel,
                        nonce = toastNonce,
                        isError = toastIsError,
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .padding(bottom = YankSpace.s1),
                    )
                }

                SnackbarHost(hostState = snackbarHostState, modifier = Modifier.align(Alignment.CenterHorizontally))
                SearchField(
                    query = query,
                    onQueryChange = { query = it },
                    modifier = Modifier.padding(
                        start = YankSpace.s4, end = YankSpace.s4,
                        top = YankSpace.s3, bottom = YankSpace.s4,
                    ),
                )
            }
        }
    }

    val actionTarget = actionsClip
    if (actionTarget != null) {
        ClipActionsSheet(
            clip = actionTarget,
            repository = repository,
            canShareLink = syncState.connected,
            onDismiss = { actionsClip = null },
            onOpenImage = {
                actionsClip = null
                fullImageClip = actionTarget
            },
            onCopy = {
                actionsClip = null
                copyClip(actionTarget)
            },
            onSave = {
                actionsClip = null
                saveClipNow(actionTarget)
            },
            onSaveAsSnippet = {
                actionsClip = null
                saveProblem = null
                savingClip = actionTarget
            },
            onRemoveFromSaved = {
                actionsClip = null
                removeFromSaved(actionTarget)
            },
            onEdit = {
                actionsClip = null
                scope.launch {
                    editingInitialText = repository.fullTextFor(actionTarget).orEmpty()
                    editingClip = actionTarget
                }
            },
            onShareLink = {
                actionsClip = null
                createShareLink(actionTarget)
            },
            onDelete = {
                actionsClip = null
                deleteClip(actionTarget)
            },
        )
    }

    val toSave = savingClip
    if (toSave != null) {
        SaveClipDialog(
            initialName = SavedContent.textOf(toSave)?.let(SavedContent::nameFor).orEmpty(),
            problem = saveProblem,
            onDismiss = { savingClip = null },
            onSave = { name, keyword -> saveClip(toSave, name, keyword) },
        )
    }

    val toRemove = removingSaved
    if (toRemove != null) {
        RemoveSavedDialog(
            title = toRemove.title,
            onDismiss = { removingSaved = null },
            onRemove = {
                removingSaved = null
                removeSavedItem(toRemove)
            },
        )
    }

    val previewImageClip = fullImageClip
    if (previewImageClip != null) {
        ImagePreviewDialog(
            clip = previewImageClip,
            repository = repository,
            appLockEnabled = appLockEnabled,
            onDismiss = { fullImageClip = null },
        )
    }

    val toEdit = editingClip
    if (toEdit != null) {
        EditClipDialog(
            initialText = editingInitialText,
            onDismiss = { editingClip = null },
            onSave = { newText ->
                editingClip = null
                scope.launch {
                    val updated = repository.updateText(toEdit.id, newText)
                    if (updated != null) {
                        syncEngine.requestBackgroundSync()
                        performYankHaptic(view, YankHaptic.CONFIRM)
                        showToast("Saved")
                    }
                }
            },
        )
    }
}

@Composable
private fun ClipsHeader(tab: Int, onSelect: (Int) -> Unit, onOpenSettings: () -> Unit) {
    val colors = LocalYankColors.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s2)
            .clip(RoundedCornerShape(bottomStart = YankRadius.block, bottomEnd = YankRadius.block))
            .background(colors.ground)
            .statusBarsPadding()
            .padding(bottom = YankSpace.s4),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = SEARCH_PADDING, top = LATEST_PADDING_V, end = SEARCH_PADDING, bottom = YankSpace.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
        ) {
            YankAppTile()
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = stringResource(R.string.app_name),
                    color = colors.onGround,
                    style = MaterialTheme.typography.displaySmall,
                )
                Text(
                    text = stringResource(R.string.identity_word),
                    color = colors.highlight,
                    style = MaterialTheme.typography.labelMedium,
                )
            }
            YankGroundIconButton(Icons.Outlined.Settings, "Settings", onOpenSettings)
        }
        YankSegmented(
            options = TAB_LABELS,
            selectedIndex = tab,
            onSelect = onSelect,
            modifier = Modifier.padding(horizontal = YankSpace.s4),
        )
    }
}

@Composable
private fun SearchField(
    query: String,
    onQueryChange: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = SEARCH_HEIGHT)
            .clip(CircleShape)
            .background(colors.card)
            .border(YankHairline.width, if (focused) colors.highlight else colors.controlBorder, CircleShape)
            .padding(start = SEARCH_PADDING, end = if (query.isNotEmpty()) YankSpace.s1 else SEARCH_PADDING),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
    ) {
        Icon(
            imageVector = Icons.Outlined.Search,
            contentDescription = null,
            tint = colors.text,
            modifier = Modifier.size(SEARCH_ICON),
        )
        Box(
            modifier = Modifier.weight(1f),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (query.isEmpty()) {
                Text(text = "Search", fontSize = YankType.body, color = colors.text2)
            }
            BasicTextField(
                value = query,
                onValueChange = onQueryChange,
                singleLine = true,
                interactionSource = source,
                textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.text),
                cursorBrush = SolidColor(colors.text),
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics { contentDescription = "Search clips" },
            )
        }
        if (query.isNotEmpty()) {
            IconButton(onClick = { onQueryChange("") }) {
                Icon(
                    imageVector = Icons.Outlined.Close,
                    contentDescription = "Clear search",
                    tint = colors.text2,
                )
            }
        }
    }
}

@Composable
private fun StatusRow(
    message: String,
    isProblem: Boolean,
    actionLabel: String,
    onAction: () -> Unit,
    secondaryLabel: String? = null,
    onSecondary: (() -> Unit)? = null,
) {
    val colors = LocalYankColors.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4)
            .padding(top = YankSpace.s3)
            .clip(RoundedCornerShape(YankRadius.inset))
            .background(colors.card)
            .heightIn(min = STATUS_MIN_HEIGHT)
            .padding(start = YankSpace.s3, end = YankSpace.s1),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
    ) {
        if (isProblem) {
            Box(
                modifier = Modifier
                    .size(STATUS_DOT)
                    .clip(CircleShape)
                    .background(colors.bad),
            )
        }
        Text(
            text = message,
            fontSize = YankType.meta,
            modifier = Modifier.weight(1f),
        )
        if (secondaryLabel != null && onSecondary != null) {
            YankSecondaryButton(onClick = onSecondary) {
                Text(text = secondaryLabel, fontSize = YankType.meta)
            }
        }
        YankSecondaryButton(onClick = onAction) {
            Text(text = actionLabel, fontSize = YankType.meta)
        }
    }
}

@Composable
private fun LatestCard(
    clip: ClipEntity,
    meta: String,
    onCopy: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4)
            .yankCardShadow()
            .clip(RoundedCornerShape(YankRadius.card))
            .background(colors.card)
            .padding(start = SEARCH_PADDING, end = LATEST_PADDING_V, top = LATEST_PADDING_V, bottom = LATEST_PADDING_V),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = "From $meta",
                style = MaterialTheme.typography.bodySmall,
                color = colors.text2,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = ClipRepository.displayTitle(clip),
                style = MaterialTheme.typography.labelLarge,
                fontFamily = if (ClipRepository.classify(clip).kind == ClipKind.CODE) FontFamily.Monospace else null,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        YankButton(onClick = onCopy, style = YankButtonStyle.Highlight) {
            Text(text = "Copy")
        }
    }
}

@Composable
private fun GroupHeader(title: String, modifier: Modifier = Modifier) {
    SectionLabel(
        text = title,
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = GROUP_LABEL_INSET, vertical = GROUP_GAP),
    )
}

@Composable
private fun ClipCardList(cardRanges: List<IntRange>, content: LazyListScope.() -> Unit) {
    val state = rememberLazyListState()
    Box(modifier = Modifier.fillMaxSize()) {
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            state = state,
            contentPadding = PaddingValues(vertical = YankSpace.s4),
            content = content,
        )
        ListCardShadows(
            state = state,
            cardRanges = cardRanges,
            modifier = Modifier.matchParentSize().clipToBounds().zIndex(-1f),
        )
    }
}

@Composable
private fun ListCardShadows(state: LazyListState, cardRanges: List<IntRange>, modifier: Modifier) {
    Layout(
        modifier = modifier,
        content = { repeat(cardRanges.size) { Box(modifier = Modifier.yankCardShadow()) } },
    ) { measurables, constraints ->
        val info = state.layoutInfo
        val inset = YankSpace.s4.roundToPx()
        val width = (constraints.maxWidth - 2 * inset).coerceAtLeast(0)
        val height = constraints.maxHeight
        val extension = YankControlTarget.phoneRow.roundToPx()
        val shadows = measurables.mapIndexedNotNull { index, measurable ->
            val card = cardRanges[index]
            val first = info.visibleItemsInfo.firstOrNull { it.index in card } ?: return@mapIndexedNotNull null
            val last = info.visibleItemsInfo.last { it.index in card }
            val top = if (first.index == card.first) first.offset + info.beforeContentPadding else -extension
            val bottom = if (last.index == card.last) last.offset + last.size + info.beforeContentPadding else height + extension
            measurable.measure(Constraints.fixed(width, (bottom - top).coerceAtLeast(0))) to top
        }
        layout(constraints.maxWidth, height) {
            for ((shadow, top) in shadows) shadow.place(inset, top)
        }
    }
}

private fun Modifier.listCardRow(first: Boolean, last: Boolean): Modifier {
    val top = if (first) YankRadius.card else 0.dp
    val bottom = if (last) YankRadius.card else 0.dp
    return padding(horizontal = YankSpace.s4)
        .clip(RoundedCornerShape(topStart = top, topEnd = top, bottomStart = bottom, bottomEnd = bottom))
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun YankRow(
    leading: @Composable () -> Unit,
    title: String,
    titleMono: Boolean,
    trailing: String,
    trailingMono: Boolean,
    showDivider: Boolean,
    onClick: () -> Unit,
    onLongClick: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    val rowHeight = YankControlTarget.phoneRow - (if (showDivider) YankHairline.width else 0.dp)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .background(colors.card)
            .combinedClickable(onClick = onClick, onLongClick = onLongClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = rowHeight)
                .padding(horizontal = YankSpace.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
        ) {
            leading()
            Text(
                text = title,
                style = MaterialTheme.typography.bodyLarge,
                fontFamily = if (titleMono) FontFamily.Monospace else null,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (trailing.isNotEmpty()) {
                Text(
                    text = trailing,
                    style = MaterialTheme.typography.bodySmall,
                    fontFamily = if (trailingMono) FontFamily.Monospace else null,
                    color = colors.text2,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.widthIn(max = ROW_META_WIDTH),
                )
            }
        }
        if (showDivider) {
            HorizontalDivider(thickness = YankHairline.width, color = colors.divider)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SwipeableClipRow(
    clip: ClipEntity,
    meta: String,
    showDivider: Boolean,
    repository: ClipRepository,
    onTap: () -> Unit,
    onLongPress: () -> Unit,
    onSave: () -> Unit,
    onDelete: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    val dismissState = rememberSwipeToDismissBoxState()

    SwipeToDismissBox(
        state = dismissState,
        modifier = modifier,
        enableDismissFromStartToEnd = !clip.isPinned,
        onDismiss = { direction ->
            when (direction) {
                SwipeToDismissBoxValue.StartToEnd -> scope.launch {
                    dismissState.snapTo(SwipeToDismissBoxValue.Settled)
                    onSave()
                }
                SwipeToDismissBoxValue.EndToStart -> scope.launch {
                    dismissState.snapTo(SwipeToDismissBoxValue.Settled)
                    onDelete()
                }
                SwipeToDismissBoxValue.Settled -> Unit
            }
        },
        backgroundContent = {
            val direction = dismissState.dismissDirection
            val saving = direction == SwipeToDismissBoxValue.StartToEnd
            val deleting = direction == SwipeToDismissBoxValue.EndToStart
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        when {
                            saving -> colors.highlight
                            deleting -> colors.bad
                            else -> Color.Transparent
                        },
                    )
                    .padding(horizontal = YankSpace.s5),
                contentAlignment = if (saving) Alignment.CenterStart else Alignment.CenterEnd,
            ) {
                if (saving) {
                    Icon(
                        imageVector = Icons.Outlined.BookmarkBorder,
                        contentDescription = "Save",
                        tint = colors.ink,
                    )
                } else if (deleting) {
                    Icon(
                        imageVector = Icons.Outlined.Delete,
                        contentDescription = "Delete",
                        tint = MaterialTheme.colorScheme.onError,
                    )
                }
            }
        },
    ) {
        YankRow(
            leading = { ClipPreview(clip = clip, repository = repository) },
            title = ClipRepository.displayTitle(clip),
            titleMono = ClipRepository.classify(clip).kind == ClipKind.CODE,
            trailing = meta,
            trailingMono = false,
            showDivider = showDivider,
            onClick = onTap,
            onLongClick = onLongPress,
        )
    }
}

@Composable
private fun CenteredMessage(text: String) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = YankSpace.s5),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = text,
            fontSize = YankType.body,
            color = LocalYankColors.current.text2,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun LoadingRows() {
    val colors = LocalYankColors.current
    Column(modifier = Modifier.fillMaxSize().padding(top = YankSpace.s4)) {
        for (width in SKELETON_WIDTHS) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = YankControlTarget.phoneRow)
                    .padding(horizontal = YankSpace.s4)
                    .semantics { contentDescription = "Loading" },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
            ) {
                Box(
                    modifier = Modifier
                        .size(CLIP_MARK_SIZE)
                        .clip(RoundedCornerShape(SKELETON_MARK_CORNER))
                        .background(colors.fill),
                )
                Box(
                    modifier = Modifier
                        .width(width)
                        .height(SKELETON_BAR)
                        .clip(RoundedCornerShape(SKELETON_BAR / 2))
                        .background(colors.fill),
                )
            }
        }
    }
}
