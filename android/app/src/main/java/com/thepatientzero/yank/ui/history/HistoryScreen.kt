// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.history

import android.content.Intent
import android.util.Log
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.content.FileProvider
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.ClipTimeGroup
import com.thepatientzero.yank.data.PendingDeleteController
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.ShareExpiryOption
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.ClipPreview
import com.thepatientzero.yank.ui.components.CopiedCapsule
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.components.decodeSampledBitmap
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val HISTORY_TAG = "YankHistoryScreen"
private const val CONTEXT_OVERLAY_TEXT_LIMIT = 100_000
private const val SHEET_IMAGE_SAMPLE_PX = 1024
private const val FULL_IMAGE_SAMPLE_PX = 2048
private const val CAPSULE_DURATION_MS = 1500L
private const val PROBLEM_STRIP_ALPHA = 0.08f
private val CONTEXT_PREVIEW_MAX_HEIGHT = 240.dp

private data class FileSearchHits(val needle: String, val ids: Set<String>)

private sealed interface HistoryRow {
    data class Header(val group: ClipTimeGroup) : HistoryRow
    data class Clip(val clip: ClipEntity, val showTopDivider: Boolean) : HistoryRow
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun HistoryScreen(
    clips: List<ClipEntity>?,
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
    onOpenSync: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current
    val reduceMotion = LocalReduceMotion.current

    val liveClips = clips.orEmpty()

    var query by remember { mutableStateOf("") }
    var selectMode by remember { mutableStateOf(false) }
    var selectedIds by remember { mutableStateOf(setOf<String>()) }
    var menuClip by remember { mutableStateOf<ClipEntity?>(null) }
    var fullImageClip by remember { mutableStateOf<ClipEntity?>(null) }
    var editingClip by remember { mutableStateOf<ClipEntity?>(null) }
    var editingInitialText by remember { mutableStateOf("") }
    var shareLinkClip by remember { mutableStateOf<ClipEntity?>(null) }
    var pressedClipId by remember { mutableStateOf<String?>(null) }
    var dismissedSyncError by remember { mutableStateOf<String?>(null) }

    var capsuleVisible by remember { mutableStateOf(false) }
    var capsuleLabel by remember { mutableStateOf("Copied") }
    var capsuleIsError by remember { mutableStateOf(false) }
    var capsuleNonce by remember { mutableIntStateOf(0) }

    val snackbarHostState = remember { SnackbarHostState() }
    val scrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    val pendingDeleteBatch by pendingDeleteController.batch.collectAsState()

    LaunchedEffect(capsuleNonce) {
        if (capsuleNonce > 0) {
            capsuleVisible = true
            delay(CAPSULE_DURATION_MS)
            capsuleVisible = false
            pressedClipId = null
        }
    }

    fun showCapsule(label: String, clipId: String? = null, isError: Boolean = false) {
        capsuleLabel = label
        capsuleIsError = isError
        pressedClipId = clipId
        capsuleNonce += 1
    }

    fun restorePendingDeletes() {
        scope.launch {
            try {
                val restored = pendingDeleteController.undo()
                if (restored > 0) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                    showCapsule(if (restored == 1) "Clip restored" else "$restored clips restored")
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(HISTORY_TAG, "Could not restore deleted clips: ${error.message}", error)
                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                showCapsule("Could not restore clips", isError = true)
            }
        }
    }

    LaunchedEffect(pendingDeleteBatch.generation) {
        snackbarHostState.currentSnackbarData?.dismiss()
        val count = pendingDeleteBatch.ids.size
        if (count == 0 || pendingDeleteBatch.commitFailed) return@LaunchedEffect
        val message = if (count == 1) "Clip deleted" else "$count clips deleted"
        val result = snackbarHostState.showSnackbar(
            message = message,
            actionLabel = "Undo",
            duration = SnackbarDuration.Indefinite,
        )
        if (result == SnackbarResult.ActionPerformed) {
            restorePendingDeletes()
        }
    }

    fun copyClip(clip: ClipEntity, plainTextOnly: Boolean = false) {
        scope.launch {
            if (ClipboardCapture.copyToClipboard(context, repository, clip, plainTextOnly)) {
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                showCapsule(if (plainTextOnly) "Copied plain text" else "Copied", clip.id)
            } else {
                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                showCapsule("Could not copy clip", isError = true)
            }
        }
    }

    fun deleteClipsWithUndo(ids: Set<String>) {
        if (ids.isEmpty()) return
        scope.launch {
            try {
                val staged = pendingDeleteController.stageDelete(ids)
                if (staged > 0) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(HISTORY_TAG, "Could not delete clips: ${error.message}", error)
                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                showCapsule("Could not delete clip", isError = true)
            }
        }
    }

    fun shareClipViaSystem(clip: ClipEntity) {
        if (appLockManager.refreshLockState()) return
        val lockGeneration = appLockManager.currentLockGeneration()
        scope.launch {
            if (clip.type == ClipRepository.TYPE_IMAGE && clip.imageFilename != null) {
                val file = repository.imageFileFor(clip.imageFilename)
                if (file.exists()) {
                    if (appLockManager.refreshLockState() || appLockManager.currentLockGeneration() != lockGeneration) {
                        return@launch
                    }
                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
                    val shareIntent = Intent(Intent.ACTION_SEND).apply {
                        type = "image/*"
                        putExtra(Intent.EXTRA_STREAM, uri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    context.startActivity(Intent.createChooser(shareIntent, "Share"))
                    return@launch
                }
            }
            val text = repository.fullTextFor(clip) ?: return@launch
            if (appLockManager.refreshLockState() || appLockManager.currentLockGeneration() != lockGeneration) {
                return@launch
            }
            val shareIntent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
            }
            context.startActivity(Intent.createChooser(shareIntent, "Share"))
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

    val filteredClips = remember(liveClips, query, fileHits) {
        val needle = query.trim().lowercase()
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

    val rows = remember(filteredClips) {
        val grouped = linkedMapOf<ClipTimeGroup, MutableList<ClipEntity>>()
        for (group in ClipTimeGroup.entries) grouped[group] = mutableListOf()
        for (clip in filteredClips) {
            grouped[ClipRepository.timeGroupFor(clip)]?.add(clip)
        }
        buildList {
            for ((group, items) in grouped) {
                if (items.isEmpty()) continue
                add(HistoryRow.Header(group))
                items.forEachIndexed { index, clip ->
                    add(HistoryRow.Clip(clip, showTopDivider = index > 0))
                }
            }
        }
    }

    val visibleSyncError = syncState.errorMessage?.takeIf {
        syncState.connected && it != dismissedSyncError
    }

    Scaffold(
        modifier = Modifier
            .fillMaxSize()
            .nestedScroll(scrollBehavior.nestedScrollConnection),
        containerColor = MaterialTheme.colorScheme.surface,
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        snackbarHost = {
            SnackbarHost(
                hostState = snackbarHostState,
                modifier = Modifier
                    .navigationBarsPadding()
                    .padding(bottom = 76.dp),
            )
        },
        topBar = {
            LargeTopAppBar(
                title = {
                    if (selectMode) {
                        Text(
                            text = if (selectedIds.isEmpty()) "Select clips" else "${selectedIds.size} selected",
                            style = MaterialTheme.typography.titleLarge,
                        )
                    } else {
                        YankWordmark(fontSize = YankTypeScale.display)
                    }
                },
                navigationIcon = {
                    if (selectMode) {
                        TextButton(
                            onClick = {
                                selectMode = false
                                selectedIds = emptySet()
                            },
                        ) {
                            Text("Done", color = yankColors.accentForeground)
                        }
                    }
                },
                actions = {
                    if (selectMode) {
                        IconButton(
                            enabled = selectedIds.isNotEmpty(),
                            onClick = {
                                val ids = selectedIds
                                val allPinned = liveClips.filter { it.id in ids }.all { it.isPinned }
                                scope.launch {
                                    repository.setPinned(ids, pinned = !allPinned)
                                    syncEngine.requestBackgroundSync()
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                    selectMode = false
                                    selectedIds = emptySet()
                                }
                            },
                        ) {
                            Icon(Icons.Outlined.PushPin, contentDescription = "Pin selected")
                        }
                        IconButton(
                            enabled = selectedIds.isNotEmpty(),
                            onClick = {
                                val ids = selectedIds
                                selectMode = false
                                selectedIds = emptySet()
                                deleteClipsWithUndo(ids)
                            },
                        ) {
                            Icon(
                                Icons.Outlined.Delete,
                                contentDescription = "Delete selected",
                                tint = if (selectedIds.isNotEmpty()) yankColors.danger else yankColors.secondaryInk,
                            )
                        }
                    } else {
                        if (liveClips.isNotEmpty()) {
                            TextButton(
                                onClick = {
                                    selectMode = true
                                    selectedIds = emptySet()
                                },
                            ) {
                                Text(
                                    text = "Select",
                                    color = yankColors.accentForeground,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            }
                        }
                        if (syncState.connected) {
                            IconButton(
                                enabled = !syncState.isSyncing,
                                onClick = {
                                    dismissedSyncError = null
                                    scope.launch {
                                        syncEngine.syncNow()
                                        if (syncEngine.state.value.errorMessage == null) {
                                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                            showCapsule("Synced")
                                        }
                                    }
                                },
                            ) {
                                Icon(
                                    imageVector = Icons.Outlined.Sync,
                                    contentDescription = if (syncState.isSyncing) "Syncing" else "Sync now",
                                    tint = if (syncState.isSyncing) {
                                        yankColors.accentForeground
                                    } else {
                                        MaterialTheme.colorScheme.onSurfaceVariant
                                    },
                                )
                            }
                        }
                        IconButton(onClick = onOpenSettings) {
                            Icon(
                                imageVector = Icons.Outlined.Settings,
                                contentDescription = "Settings",
                            )
                        }
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.surface,
                    scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                ),
                scrollBehavior = scrollBehavior,
            )
        },
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            Column(modifier = Modifier.fillMaxSize()) {
                if (capturePaused) {
                    StatusStrip(
                        headline = "Capture paused",
                        supporting = null,
                        isDanger = false,
                        actionLabel = "Resume",
                        onAction = onResumeCapture,
                        onDismiss = null,
                    )
                }

                if (captureError != null) {
                    StatusStrip(
                        headline = "Could not save clipboard",
                        supporting = captureError,
                        isDanger = true,
                        actionLabel = null,
                        onAction = null,
                        onDismiss = onDismissCaptureError,
                    )
                }

                if (visibleSyncError != null) {
                    StatusStrip(
                        headline = "Sync problem",
                        supporting = visibleSyncError,
                        isDanger = true,
                        actionLabel = "Try again",
                        onAction = {
                            dismissedSyncError = null
                            scope.launch {
                                syncEngine.syncNow()
                                if (syncEngine.state.value.errorMessage == null) {
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                    showCapsule("Synced")
                                }
                            }
                        },
                        onDismiss = { dismissedSyncError = visibleSyncError },
                    )
                }

                if (pendingDeleteBatch.commitFailed && pendingDeleteBatch.ids.isNotEmpty()) {
                    val failedCount = pendingDeleteBatch.ids.size
                    StatusStrip(
                        headline = if (failedCount == 1) "Could not delete clip" else "Could not delete clips",
                        supporting = "These clips are still hidden.",
                        isDanger = true,
                        actionLabel = "Retry",
                        onAction = { pendingDeleteController.retryCommit() },
                        onDismiss = null,
                        secondaryActionLabel = "Undo",
                        onSecondaryAction = { restorePendingDeletes() },
                    )
                }

                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                ) {
                    when {
                        clips == null -> {
                            LoadingHistoryState(
                                reduceMotion = reduceMotion,
                                modifier = Modifier
                                    .fillMaxSize()
                                    .padding(bottom = 84.dp),
                            )
                        }
                        rows.isEmpty() -> {
                            EmptyHistoryState(
                                query = query.trim(),
                                modifier = Modifier
                                    .fillMaxSize()
                                    .padding(bottom = 84.dp),
                            )
                        }
                        else -> {
                            LazyColumn(
                                modifier = Modifier.fillMaxSize(),
                                contentPadding = PaddingValues(bottom = 96.dp),
                            ) {
                                itemsIndexed(
                                    items = rows,
                                    key = { _, row ->
                                        when (row) {
                                            is HistoryRow.Header -> "header_${row.group.name}"
                                            is HistoryRow.Clip -> row.clip.id
                                        }
                                    },
                                ) { _, row ->
                                    val itemModifier = if (reduceMotion) Modifier else Modifier.animateItem()
                                    when (row) {
                                        is HistoryRow.Header -> {
                                            Text(
                                                text = row.group.title,
                                                fontSize = YankTypeScale.body,
                                                fontWeight = FontWeight.SemiBold,
                                                color = yankColors.secondaryInk,
                                                modifier = itemModifier
                                                    .fillMaxWidth()
                                                    .padding(
                                                        start = YankSpace.xl,
                                                        end = YankSpace.xl,
                                                        top = YankSpace.lg,
                                                        bottom = YankSpace.xs,
                                                    ),
                                            )
                                        }

                                        is HistoryRow.Clip -> {
                                            val clip = row.clip
                                            val isSelected = clip.id in selectedIds
                                            val isPressed = clip.id == pressedClipId

                                            if (selectMode) {
                                                ClipRowContent(
                                                    clip = clip,
                                                    repository = repository,
                                                    showTopDivider = row.showTopDivider,
                                                    isPressed = isSelected,
                                                    selectMode = true,
                                                    selected = isSelected,
                                                    onTap = {
                                                        selectedIds = if (isSelected) {
                                                            selectedIds - clip.id
                                                        } else {
                                                            selectedIds + clip.id
                                                        }
                                                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                    },
                                                    onLongPress = {},
                                                    modifier = itemModifier,
                                                )
                                            } else {
                                                SwipeableClipRow(
                                                    clip = clip,
                                                    repository = repository,
                                                    showTopDivider = row.showTopDivider,
                                                    isPressed = isPressed,
                                                    onTap = { copyClip(clip) },
                                                    onLongPress = {
                                                        performYankHaptic(view, hapticsEnabled, YankHaptic.LONG_PRESS)
                                                        menuClip = clip
                                                    },
                                                    onPinToggle = {
                                                        scope.launch {
                                                            val updated = repository.togglePin(clip.id)
                                                            syncEngine.requestBackgroundSync()
                                                            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                            if (updated != null) {
                                                                showCapsule(
                                                                    if (updated.isPinned) "Pinned" else "Unpinned",
                                                                )
                                                            }
                                                        }
                                                    },
                                                    onDelete = { deleteClipsWithUndo(setOf(clip.id)) },
                                                    modifier = itemModifier,
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (clips != null && (liveClips.isNotEmpty() || query.isNotEmpty())) {
                FloatingSearchField(
                    query = query,
                    onQueryChange = { query = it },
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .navigationBarsPadding()
                        .imePadding()
                        .padding(horizontal = YankSpace.xl, vertical = YankSpace.lg),
                )
            }

            CopiedCapsule(
                visible = capsuleVisible,
                label = capsuleLabel,
                nonce = capsuleNonce,
                isError = capsuleIsError,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = YankSpace.md),
            )
        }
    }

    val target = menuClip
    if (target != null) {
        ClipContextBottomSheet(
            clip = target,
            repository = repository,
            syncEngine = syncEngine,
            syncState = syncState,
            appLockManager = appLockManager,
            onDismiss = { menuClip = null },
            onOpenImageFullscreen = {
                menuClip = null
                fullImageClip = target
            },
            onCopy = {
                menuClip = null
                copyClip(target, plainTextOnly = false)
            },
            onCopyPlain = {
                menuClip = null
                copyClip(target, plainTextOnly = true)
            },
            onTogglePin = {
                menuClip = null
                scope.launch {
                    val updated = repository.togglePin(target.id)
                    syncEngine.requestBackgroundSync()
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                    if (updated != null) {
                        showCapsule(if (updated.isPinned) "Pinned" else "Unpinned")
                    }
                }
            },
            onEdit = {
                menuClip = null
                scope.launch {
                    editingInitialText = repository.fullTextFor(target).orEmpty()
                    editingClip = target
                }
            },
            onShare = {
                menuClip = null
                shareClipViaSystem(target)
            },
            onOneTapLinkCreated = { link ->
                menuClip = null
                if (appLockManager.refreshLockState()) return@ClipContextBottomSheet
                if (ClipboardCapture.copyPlainText(context, repository, link)) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                    showCapsule("Link copied")
                } else {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                    showCapsule("Could not copy link", isError = true)
                }
            },
            onMoreLinkOptions = {
                menuClip = null
                shareLinkClip = target
            },
            onOpenSyncSettings = {
                menuClip = null
                onOpenSync()
            },
            onDelete = {
                menuClip = null
                deleteClipsWithUndo(setOf(target.id))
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
                        performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        showCapsule("Saved")
                    }
                }
            },
        )
    }

    val toShareLink = shareLinkClip
    if (toShareLink != null) {
        CreateShareLinkDialog(
            clip = toShareLink,
            syncEngine = syncEngine,
            appLockManager = appLockManager,
            onDismiss = { shareLinkClip = null },
            onLinkCreated = { link ->
                shareLinkClip = null
                if (appLockManager.refreshLockState()) return@CreateShareLinkDialog
                if (ClipboardCapture.copyPlainText(context, repository, link)) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                    showCapsule("Link copied")
                } else {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                    showCapsule("Could not copy link", isError = true)
                }
            },
        )
    }
}

@Composable
private fun StatusStrip(
    headline: String,
    supporting: String?,
    isDanger: Boolean,
    actionLabel: String?,
    onAction: (() -> Unit)?,
    onDismiss: (() -> Unit)?,
    secondaryActionLabel: String? = null,
    onSecondaryAction: (() -> Unit)? = null,
) {
    val yankColors = LocalYankColors.current
    val bgColor = if (isDanger) {
        yankColors.danger.copy(alpha = PROBLEM_STRIP_ALPHA)
    } else {
        MaterialTheme.colorScheme.surfaceContainerHigh
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .background(bgColor)
            .padding(
                start = YankSpace.xl,
                end = if (onDismiss != null) YankSpace.xs else YankSpace.xl,
                top = YankSpace.sm,
                bottom = YankSpace.sm,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.md),
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(YankSpace.xxs),
        ) {
            Text(
                text = headline,
                fontSize = YankTypeScale.control,
                fontWeight = FontWeight.SemiBold,
                color = if (isDanger) yankColors.danger else MaterialTheme.colorScheme.onSurface,
            )
            if (supporting != null) {
                Text(
                    text = supporting,
                    fontSize = YankTypeScale.control,
                    color = yankColors.secondaryInk,
                )
            }
        }
        if (actionLabel != null && onAction != null) {
            TextButton(onClick = onAction) {
                Text(
                    text = actionLabel,
                    fontSize = YankTypeScale.control,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
        if (secondaryActionLabel != null && onSecondaryAction != null) {
            TextButton(onClick = onSecondaryAction) {
                Text(
                    text = secondaryActionLabel,
                    fontSize = YankTypeScale.control,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
        if (onDismiss != null) {
            IconButton(
                onClick = onDismiss,
                modifier = Modifier.size(YankControlTarget.touch),
            ) {
                Icon(
                    imageVector = Icons.Outlined.Close,
                    contentDescription = "Dismiss",
                    tint = yankColors.secondaryInk,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SwipeableClipRow(
    clip: ClipEntity,
    repository: ClipRepository,
    showTopDivider: Boolean,
    isPressed: Boolean,
    onTap: () -> Unit,
    onLongPress: () -> Unit,
    onPinToggle: () -> Unit,
    onDelete: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    val dismissState = rememberSwipeToDismissBoxState()

    SwipeToDismissBox(
        state = dismissState,
        modifier = modifier,
        onDismiss = { direction ->
            when (direction) {
                SwipeToDismissBoxValue.StartToEnd -> {
                    scope.launch {
                        dismissState.snapTo(SwipeToDismissBoxValue.Settled)
                        onPinToggle()
                    }
                }
                SwipeToDismissBoxValue.EndToStart -> {
                    scope.launch {
                        dismissState.snapTo(SwipeToDismissBoxValue.Settled)
                        onDelete()
                    }
                }
                SwipeToDismissBoxValue.Settled -> Unit
            }
        },
        backgroundContent = {
            val direction = dismissState.dismissDirection
            val bgColor = when (direction) {
                SwipeToDismissBoxValue.StartToEnd -> yankColors.pinSwipeFill
                SwipeToDismissBoxValue.EndToStart -> yankColors.danger
                SwipeToDismissBoxValue.Settled -> Color.Transparent
            }
            val alignment = when (direction) {
                SwipeToDismissBoxValue.StartToEnd -> Alignment.CenterStart
                else -> Alignment.CenterEnd
            }
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(bgColor)
                    .padding(horizontal = YankSpace.xxxl),
                contentAlignment = alignment,
            ) {
                if (direction == SwipeToDismissBoxValue.StartToEnd) {
                    Icon(
                        imageVector = Icons.Outlined.PushPin,
                        contentDescription = if (clip.isPinned) "Unpin" else "Pin",
                        tint = Color.White,
                    )
                } else if (direction == SwipeToDismissBoxValue.EndToStart) {
                    Icon(
                        imageVector = Icons.Outlined.Delete,
                        contentDescription = "Delete",
                        tint = Color.White,
                    )
                }
            }
        },
    ) {
        ClipRowContent(
            clip = clip,
            repository = repository,
            showTopDivider = showTopDivider,
            isPressed = isPressed,
            selectMode = false,
            selected = false,
            onTap = onTap,
            onLongPress = onLongPress,
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ClipRowContent(
    clip: ClipEntity,
    repository: ClipRepository,
    showTopDivider: Boolean,
    isPressed: Boolean,
    selectMode: Boolean,
    selected: Boolean,
    onTap: () -> Unit,
    onLongPress: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    val classification = remember(clip.id, clip.type, clip.textContent) {
        ClipRepository.classify(clip)
    }
    val title = remember(clip.id, clip.type, clip.textContent, clip.sourceApp) {
        ClipRepository.displayTitle(clip)
    }
    val subtitle = remember(clip.id, clip.sourceApp, clip.timestampMs, clip.isPinned) {
        ClipRepository.subtitleFor(clip)
    }
    val rowBg = if (isPressed) {
        MaterialTheme.colorScheme.surfaceContainerHigh
    } else {
        MaterialTheme.colorScheme.surface
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .background(rowBg),
    ) {
        if (showTopDivider) {
            HorizontalDivider(
                modifier = Modifier.padding(start = 72.dp),
                thickness = YankHairline.width,
                color = yankColors.hairline,
            )
        }
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 64.dp)
                .combinedClickable(
                    onClick = onTap,
                    onLongClick = onLongPress,
                )
                .padding(horizontal = YankSpace.xl, vertical = YankSpace.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.xl),
        ) {
            if (selectMode) {
                Checkbox(
                    checked = selected,
                    onCheckedChange = { onTap() },
                )
            }
            ClipPreview(
                clip = clip,
                repository = repository,
                size = 40.dp,
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.Center,
            ) {
                Text(
                    text = title,
                    fontSize = YankTypeScale.title,
                    lineHeight = YankTypeScale.stat,
                    fontFamily = if (classification.kind == ClipKind.CODE) FontFamily.Monospace else FontFamily.SansSerif,
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Spacer(modifier = Modifier.height(YankSpace.xxs))
                Text(
                    text = subtitle,
                    fontSize = YankTypeScale.body,
                    lineHeight = YankTypeScale.title,
                    color = yankColors.secondaryInk,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun FloatingSearchField(
    query: String,
    onQueryChange: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    Surface(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = YankControlTarget.touch),
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        tonalElevation = 2.dp,
        shadowElevation = 2.dp,
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = YankSpace.xl,
                    end = if (query.isNotEmpty()) YankSpace.xs else YankSpace.xl,
                    top = YankSpace.xs,
                    bottom = YankSpace.xs,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.lg),
        ) {
            Icon(
                imageVector = Icons.Outlined.Search,
                contentDescription = null,
                tint = yankColors.secondaryInk,
                modifier = Modifier.size(20.dp),
            )
            Box(
                modifier = Modifier.weight(1f),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (query.isEmpty()) {
                    Text(
                        text = "Search",
                        fontSize = YankTypeScale.title,
                        color = yankColors.secondaryInk,
                    )
                }
                BasicTextField(
                    value = query,
                    onValueChange = onQueryChange,
                    singleLine = true,
                    textStyle = TextStyle(
                        fontSize = YankTypeScale.title,
                        color = MaterialTheme.colorScheme.onSurface,
                    ),
                    cursorBrush = SolidColor(yankColors.accentForeground),
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { contentDescription = "Search clips" },
                )
            }
            if (query.isNotEmpty()) {
                IconButton(
                    onClick = { onQueryChange("") },
                    modifier = Modifier.size(YankControlTarget.touch),
                ) {
                    Icon(
                        imageVector = Icons.Outlined.Close,
                        contentDescription = "Clear search",
                        tint = yankColors.secondaryInk,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ClipContextBottomSheet(
    clip: ClipEntity,
    repository: ClipRepository,
    syncEngine: SyncEngine,
    syncState: SyncUiState,
    appLockManager: AppLockManager,
    onDismiss: () -> Unit,
    onOpenImageFullscreen: () -> Unit,
    onCopy: () -> Unit,
    onCopyPlain: () -> Unit,
    onTogglePin: () -> Unit,
    onEdit: () -> Unit,
    onShare: () -> Unit,
    onOneTapLinkCreated: (String) -> Unit,
    onMoreLinkOptions: () -> Unit,
    onOpenSyncSettings: () -> Unit,
    onDelete: () -> Unit,
) {
    val yankColors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val classification = remember(clip.id, clip.type, clip.textContent) {
        ClipRepository.classify(clip)
    }
    val subtitle = remember(clip.id, clip.sourceApp, clip.timestampMs, clip.isPinned) {
        ClipRepository.subtitleFor(clip)
    }

    var creatingShareLink by remember(clip.id) { mutableStateOf(false) }
    var shareError by remember(clip.id) { mutableStateOf<String?>(null) }

    var previewText by remember(clip.id, clip.textContent, clip.textFilename) {
        mutableStateOf(
            clip.textContent?.trim().takeIf { !it.isNullOrEmpty() } ?: ClipRepository.displayTitle(clip),
        )
    }
    LaunchedEffect(clip.id, clip.textFilename) {
        if (clip.textFilename == null) return@LaunchedEffect
        val full = repository.fullTextFor(clip)?.trim().orEmpty()
        if (full.isNotEmpty()) {
            previewText = if (full.length > CONTEXT_OVERLAY_TEXT_LIMIT) {
                full.take(CONTEXT_OVERLAY_TEXT_LIMIT)
            } else {
                full
            }
        }
    }

    val imageBitmap = produceState<ImageBitmap?>(initialValue = null, clip.id, clip.imageFilename) {
        if (clip.type != ClipRepository.TYPE_IMAGE) return@produceState
        val filename = clip.imageFilename ?: return@produceState
        value = withContext(Dispatchers.IO) {
            val file = repository.imageFileFor(filename)
            if (!file.exists()) return@withContext null
            decodeSampledBitmap(file.absolutePath, SHEET_IMAGE_SAMPLE_PX)?.asImageBitmap()
        }
    }.value

    ModalBottomSheet(
        onDismissRequest = { if (!creatingShareLink) onDismiss() },
        sheetState = sheetState,
        containerColor = MaterialTheme.colorScheme.surface,
        shape = RoundedCornerShape(topStart = YankRadius.window, topEnd = YankRadius.window),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(bottom = YankSpace.lg),
        ) {
            Surface(
                shape = RoundedCornerShape(YankRadius.lg),
                color = yankColors.surfaceRaised,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = YankSpace.xl),
            ) {
                if (clip.type == ClipRepository.TYPE_IMAGE) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .then(
                                if (imageBitmap != null) {
                                    Modifier.clickable(onClick = onOpenImageFullscreen)
                                } else {
                                    Modifier
                                },
                            )
                            .padding(YankSpace.lg),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(YankSpace.sm),
                    ) {
                        if (imageBitmap != null) {
                            Image(
                                bitmap = imageBitmap,
                                contentDescription = ClipRepository.displayTitle(clip),
                                contentScale = ContentScale.Fit,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(max = CONTEXT_PREVIEW_MAX_HEIGHT)
                                    .clip(RoundedCornerShape(YankRadius.md)),
                            )
                        } else {
                            Row(
                                modifier = Modifier.padding(vertical = YankSpace.lg),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(YankSpace.md),
                            ) {
                                Icon(
                                    imageVector = Icons.Outlined.Image,
                                    contentDescription = null,
                                    tint = yankColors.secondaryInk,
                                )
                                Text(
                                    text = "Image file is unavailable on this phone",
                                    fontSize = YankTypeScale.input,
                                    color = yankColors.secondaryInk,
                                )
                            }
                        }
                        Text(
                            text = subtitle,
                            fontSize = YankTypeScale.control,
                            color = yankColors.secondaryInk,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                } else {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(YankSpace.xl),
                        verticalArrangement = Arrangement.spacedBy(YankSpace.sm),
                    ) {
                        Text(
                            text = previewText,
                            fontSize = YankTypeScale.input,
                            lineHeight = YankTypeScale.stat,
                            fontFamily = if (classification.kind == ClipKind.CODE) {
                                FontFamily.Monospace
                            } else {
                                FontFamily.SansSerif
                            },
                            color = MaterialTheme.colorScheme.onSurface,
                            modifier = Modifier
                                .heightIn(max = CONTEXT_PREVIEW_MAX_HEIGHT)
                                .verticalScroll(rememberScrollState()),
                        )
                        Text(
                            text = subtitle,
                            fontSize = YankTypeScale.control,
                            color = yankColors.secondaryInk,
                        )
                    }
                }
            }

            Spacer(modifier = Modifier.height(YankSpace.md))

            ContextMenuItem("Copy", Icons.Outlined.ContentCopy, onClick = onCopy)
            if (clip.type == ClipRepository.TYPE_TEXT) {
                ContextMenuItem("Copy as plain text", Icons.AutoMirrored.Outlined.Notes, onClick = onCopyPlain)
            }
            ContextMenuItem(if (clip.isPinned) "Unpin" else "Pin", Icons.Outlined.PushPin, onClick = onTogglePin)
            if (clip.type == ClipRepository.TYPE_TEXT) {
                ContextMenuItem("Edit", Icons.Outlined.Edit, onClick = onEdit)
            }
            ContextMenuItem("Share", Icons.Outlined.Share, onClick = onShare)

            if (syncState.connected) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = YankControlTarget.touch)
                        .clickable(enabled = !creatingShareLink) {
                            creatingShareLink = true
                            shareError = null
                            val lockGeneration = appLockManager.currentLockGeneration()
                            val isAuthorized = {
                                !appLockManager.refreshLockState() &&
                                    appLockManager.currentLockGeneration() == lockGeneration
                            }
                            scope.launch {
                                runCatching {
                                    syncEngine.createShareLink(
                                        clip = clip,
                                        option = ShareExpiryOption.ONE_VIEW,
                                        shouldContinue = isAuthorized,
                                    )
                                }
                                    .onSuccess { link ->
                                        creatingShareLink = false
                                        if (isAuthorized()) {
                                            onOneTapLinkCreated(link)
                                        } else {
                                            onDismiss()
                                        }
                                    }
                                    .onFailure { error ->
                                        creatingShareLink = false
                                        shareError = error.message ?: "Could not create link."
                                    }
                            }
                        }
                        .padding(start = YankSpace.xl, end = YankSpace.md, top = YankSpace.xs, bottom = YankSpace.xs),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(YankSpace.xxs),
                    ) {
                        Text(
                            text = if (creatingShareLink) "Creating link…" else "Share link",
                            fontSize = YankTypeScale.title,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                        Text(
                            text = ShareExpiryOption.ONE_VIEW.limitsDescription,
                            fontSize = YankTypeScale.control,
                            color = yankColors.secondaryInk,
                        )
                    }
                    TextButton(
                        enabled = !creatingShareLink,
                        onClick = onMoreLinkOptions,
                    ) {
                        Text("Options")
                    }
                }

                if (shareError != null) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = YankSpace.xl, vertical = YankSpace.xs),
                        verticalArrangement = Arrangement.spacedBy(YankSpace.xxs),
                    ) {
                        Text(
                            text = shareError.orEmpty(),
                            fontSize = YankTypeScale.body,
                            color = yankColors.danger,
                        )
                        if (syncState.webClientAddress.isBlank()) {
                            TextButton(onClick = onOpenSyncSettings) {
                                Text("Open Sync")
                            }
                        }
                    }
                }
            }

            HorizontalDivider(
                modifier = Modifier.padding(vertical = YankSpace.xs),
                thickness = YankHairline.width,
                color = yankColors.hairline,
            )
            ContextMenuItem(
                label = "Delete",
                icon = Icons.Outlined.Delete,
                tint = yankColors.danger,
                onClick = onDelete,
            )
        }
    }
}

@Composable
private fun ImagePreviewDialog(
    clip: ClipEntity,
    repository: ClipRepository,
    appLockEnabled: Boolean,
    onDismiss: () -> Unit,
) {
    val bitmap = produceState<ImageBitmap?>(initialValue = null, clip.id, clip.imageFilename) {
        val filename = clip.imageFilename ?: return@produceState
        value = withContext(Dispatchers.IO) {
            val file = repository.imageFileFor(filename)
            if (!file.exists()) return@withContext null
            decodeSampledBitmap(file.absolutePath, FULL_IMAGE_SAMPLE_PX)?.asImageBitmap()
        }
    }.value

    val securePolicy = if (appLockEnabled) SecureFlagPolicy.SecureOn else SecureFlagPolicy.Inherit
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            securePolicy = securePolicy,
        ),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .statusBarsPadding()
                .navigationBarsPadding(),
        ) {
            if (bitmap != null) {
                Image(
                    bitmap = bitmap,
                    contentDescription = ClipRepository.displayTitle(clip),
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(YankSpace.xl),
                )
            }
            IconButton(
                onClick = onDismiss,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(YankSpace.md),
            ) {
                Icon(
                    imageVector = Icons.Outlined.Close,
                    contentDescription = "Close",
                    tint = Color.White,
                )
            }
        }
    }
}

@Composable
private fun ContextMenuItem(
    label: String,
    icon: ImageVector,
    tint: Color = MaterialTheme.colorScheme.onSurface,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = YankControlTarget.touch)
            .clickable(onClick = onClick)
            .padding(horizontal = YankSpace.xl, vertical = YankSpace.md),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            fontSize = YankTypeScale.title,
            color = tint,
        )
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(18.dp),
        )
    }
}

@Composable
private fun EditClipDialog(
    initialText: String,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var text by remember(initialText) { mutableStateOf(initialText) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Edit clip") },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                minLines = 3,
                maxLines = 8,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            TextButton(
                enabled = text.isNotBlank(),
                onClick = { onSave(text) },
            ) {
                Text("Save")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

@Composable
private fun CreateShareLinkDialog(
    clip: ClipEntity,
    syncEngine: SyncEngine,
    appLockManager: AppLockManager,
    onDismiss: () -> Unit,
    onLinkCreated: (String) -> Unit,
) {
    val yankColors = LocalYankColors.current
    val scope = rememberCoroutineScope()
    var selected by remember { mutableStateOf(ShareExpiryOption.ONE_VIEW) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text("Share link options") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(YankSpace.sm)) {
                for (option in ShareExpiryOption.entries) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(enabled = !busy) { selected = option }
                            .padding(vertical = YankSpace.xs),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(
                            selected = selected == option,
                            onClick = { if (!busy) selected = option },
                        )
                        Spacer(modifier = Modifier.width(YankSpace.md))
                        Column(verticalArrangement = Arrangement.spacedBy(YankSpace.xxs)) {
                            Text(option.label)
                            Text(
                                text = option.limitsDescription,
                                fontSize = YankTypeScale.control,
                                color = yankColors.secondaryInk,
                            )
                        }
                    }
                }
                if (error != null) {
                    Text(
                        text = error.orEmpty(),
                        color = yankColors.danger,
                        fontSize = YankTypeScale.body,
                        modifier = Modifier.padding(top = YankSpace.md),
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = !busy,
                onClick = {
                    busy = true
                    error = null
                    val lockGeneration = appLockManager.currentLockGeneration()
                    val isAuthorized = {
                        !appLockManager.refreshLockState() &&
                            appLockManager.currentLockGeneration() == lockGeneration
                    }
                    scope.launch {
                        runCatching { syncEngine.createShareLink(clip, selected, shouldContinue = isAuthorized) }
                            .onSuccess {
                                if (isAuthorized()) {
                                    onLinkCreated(it)
                                } else {
                                    busy = false
                                    onDismiss()
                                }
                            }
                            .onFailure {
                                busy = false
                                error = it.message ?: "Could not create link"
                            }
                    }
                },
            ) {
                Text(if (busy) "Creating…" else "Create link")
            }
        },
        dismissButton = {
            TextButton(enabled = !busy, onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

@Composable
private fun LoadingHistoryState(
    reduceMotion: Boolean,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    Box(
        modifier = modifier,
        contentAlignment = Alignment.Center,
    ) {
        if (reduceMotion) {
            Text(
                text = "Loading…",
                fontSize = YankTypeScale.input,
                color = yankColors.secondaryInk,
            )
        } else {
            CircularProgressIndicator(
                modifier = Modifier.size(24.dp),
                strokeWidth = 2.dp,
                color = yankColors.secondaryInk,
            )
        }
    }
}

@Composable
private fun EmptyHistoryState(
    query: String,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    Box(
        modifier = modifier.padding(horizontal = YankSpace.xxxl),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = if (query.isNotEmpty()) {
                "No clips matching “$query”"
            } else {
                "Copy text or share an image to save your first clip."
            },
            fontSize = YankTypeScale.title,
            color = yankColors.secondaryInk,
            textAlign = TextAlign.Center,
        )
    }
}
