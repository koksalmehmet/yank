// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.history

import android.content.Intent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.MaterialTheme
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
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.ClipTimeGroup
import com.thepatientzero.yank.sync.ShareExpiryOption
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.ClipPreview
import com.thepatientzero.yank.ui.components.CopiedCapsule
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val CONTEXT_OVERLAY_TEXT_LIMIT = 100_000
private val CONTEXT_OVERLAY_MAX_HEIGHT = 240.dp

private data class FileSearchHits(val needle: String, val ids: Set<String>)

private sealed interface HistoryRow {
    data class Header(val group: ClipTimeGroup) : HistoryRow
    data class Clip(val clip: ClipEntity, val showTopDivider: Boolean) : HistoryRow
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun HistoryScreen(
    clips: List<ClipEntity>,
    repository: ClipRepository,
    syncEngine: SyncEngine,
    syncState: SyncUiState,
    appLockManager: AppLockManager,
    onOpenSettings: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current
    val reduceMotion = LocalReduceMotion.current

    var query by remember { mutableStateOf("") }
    var selectMode by remember { mutableStateOf(false) }
    var selectedIds by remember { mutableStateOf(setOf<String>()) }
    var menuClip by remember { mutableStateOf<ClipEntity?>(null) }
    var editingClip by remember { mutableStateOf<ClipEntity?>(null) }
    var editingInitialText by remember { mutableStateOf("") }
    var shareLinkClip by remember { mutableStateOf<ClipEntity?>(null) }
    var pressedClipId by remember { mutableStateOf<String?>(null) }

    var capsuleVisible by remember { mutableStateOf(false) }
    var capsuleLabel by remember { mutableStateOf("Copied") }
    var capsuleNonce by remember { mutableIntStateOf(0) }

    val snackbarHostState = remember { SnackbarHostState() }
    val scrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()

    DisposableEffect(Unit) {
        val app = context.applicationContext as? YankApplication
        onDispose {
            app?.applicationScope?.launch {
                if (repository.commitAllPendingDeletes()) {
                    syncEngine.requestBackgroundSync()
                }
            }
        }
    }

    LaunchedEffect(capsuleNonce) {
        if (capsuleNonce > 0) {
            capsuleVisible = true
            delay(1500L)
            capsuleVisible = false
            pressedClipId = null
        }
    }

    fun showCapsule(label: String, clipId: String? = null) {
        capsuleLabel = label
        pressedClipId = clipId
        capsuleNonce++
    }

    fun copyClip(clip: ClipEntity, plainTextOnly: Boolean = false) {
        scope.launch {
            if (ClipboardCapture.copyToClipboard(context, repository, clip, plainTextOnly)) {
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                showCapsule(if (plainTextOnly) "Copied plain text" else "Copied", clip.id)
            }
        }
    }

    fun deleteClipWithUndo(clip: ClipEntity) {
        scope.launch {
            // Keep the delete local during the Undo window so sync never commits a tombstone prematurely.
            repository.markPendingDelete(clip.id)
            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
            snackbarHostState.currentSnackbarData?.dismiss()
            val result = snackbarHostState.showSnackbar(
                message = "Clip deleted",
                actionLabel = "Undo",
                duration = SnackbarDuration.Short,
            )
            if (result == SnackbarResult.ActionPerformed) {
                repository.cancelPendingDelete(clip.id)
            } else {
                val synced = repository.commitPendingDelete(clip.id)
                if (synced) {
                    syncEngine.requestBackgroundSync()
                }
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
    LaunchedEffect(clips, query) {
        val needle = query.trim().lowercase()
        if (needle.isEmpty()) {
            fileHits = FileSearchHits(needle = "", ids = emptySet())
            return@LaunchedEffect
        }
        val hits = withContext(Dispatchers.IO) {
            buildSet {
                for (clip in clips) {
                    if (clip.textFilename == null) continue
                    if (clip.textContent?.lowercase()?.contains(needle) == true) continue
                    if (clip.sourceApp?.lowercase()?.contains(needle) == true) continue
                    if (repository.textFileContains(clip, needle)) add(clip.id)
                }
            }
        }
        fileHits = FileSearchHits(needle = needle, ids = hits)
    }

    val filteredClips = remember(clips, query, fileHits) {
        val needle = query.trim().lowercase()
        if (needle.isEmpty()) {
            clips
        } else {
            val fileIds = if (fileHits.needle == needle) fileHits.ids else emptySet()
            clips.filter { clip ->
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

    Box(modifier = Modifier.fillMaxSize()) {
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
                            YankWordmark(fontSize = 24.sp)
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
                        } else {
                            TextButton(
                                onClick = {
                                    selectMode = true
                                    selectedIds = emptySet()
                                },
                            ) {
                                Text(
                                    text = "Select",
                                    color = yankColors.accentForeground,
                                    fontWeight = FontWeight.Medium,
                                )
                            }
                        }
                    },
                    actions = {
                        if (selectMode) {
                            IconButton(
                                enabled = selectedIds.isNotEmpty(),
                                onClick = {
                                    val ids = selectedIds
                                    val allPinned = clips.filter { it.id in ids }.all { it.isPinned }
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
                                    scope.launch {
                                        val synced = repository.softDeleteMany(ids)
                                        if (synced) syncEngine.requestBackgroundSync()
                                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                        selectMode = false
                                        selectedIds = emptySet()
                                    }
                                },
                            ) {
                                Icon(
                                    Icons.Outlined.Delete,
                                    contentDescription = "Delete selected",
                                    tint = if (selectedIds.isNotEmpty()) yankColors.danger else yankColors.secondaryInk,
                                )
                            }
                        } else {
                            if (syncState.connected) {
                                IconButton(
                                    onClick = {
                                        scope.launch {
                                            syncEngine.syncNow()
                                        }
                                    },
                                ) {
                                    Icon(
                                        imageVector = Icons.Outlined.Sync,
                                        contentDescription = "Sync now",
                                        tint = if (syncState.isSyncing) yankColors.accentForeground else MaterialTheme.colorScheme.onSurfaceVariant,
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
                if (rows.isEmpty()) {
                    EmptyHistoryState(
                        hasQuery = query.isNotBlank(),
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(bottom = 84.dp),
                    )
                } else {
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
                                        fontSize = 13.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        color = yankColors.secondaryInk,
                                        modifier = itemModifier
                                            .fillMaxWidth()
                                            .padding(start = 16.dp, end = 16.dp, top = 12.dp, bottom = 4.dp),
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
                                                selectedIds = if (isSelected) selectedIds - clip.id else selectedIds + clip.id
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
                                                        showCapsule(if (updated.isPinned) "Pinned" else "Unpinned")
                                                    }
                                                }
                                            },
                                            onDelete = { deleteClipWithUndo(clip) },
                                            modifier = itemModifier,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                FloatingSearchField(
                    query = query,
                    onQueryChange = { query = it },
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .navigationBarsPadding()
                        .imePadding()
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                )
            }
        }

        CopiedCapsule(
            visible = capsuleVisible,
            label = capsuleLabel,
            nonce = capsuleNonce,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 104.dp),
        )

        AnimatedVisibility(
            visible = menuClip != null,
            enter = fadeIn(),
            exit = fadeOut(),
        ) {
            val target = menuClip
            if (target != null) {
                ClipContextOverlay(
                    clip = target,
                    repository = repository,
                    syncConnected = syncState.connected,
                    onDismiss = { menuClip = null },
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
                    onCreateShareLink = {
                        menuClip = null
                        shareLinkClip = target
                    },
                    onDelete = {
                        menuClip = null
                        deleteClipWithUndo(target)
                    },
                )
            }
        }
    }

    val toEdit = editingClip
    if (toEdit != null) {
        EditClipDialog(
            initialText = editingInitialText,
            onDismiss = { editingClip = null },
            onSave = { newText ->
                editingClip = null
                scope.launch {
                    repository.updateText(toEdit.id, newText)
                    syncEngine.requestBackgroundSync()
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
                ClipboardCapture.copyPlainText(context, repository, link)
                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                showCapsule("Link copied")
            },
        )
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
                    .padding(horizontal = 24.dp),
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
                thickness = 0.5.dp,
                color = yankColors.hairline,
            )
        }
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(64.dp)
                .combinedClickable(
                    onClick = onTap,
                    onLongClick = onLongPress,
                )
                .padding(horizontal = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(16.dp),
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
                    fontSize = 16.sp,
                    lineHeight = 20.sp,
                    fontFamily = if (classification.kind == ClipKind.CODE) FontFamily.Monospace else FontFamily.SansSerif,
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = subtitle,
                    fontSize = 13.sp,
                    lineHeight = 16.sp,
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
            .height(48.dp),
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        tonalElevation = 2.dp,
        shadowElevation = 2.dp,
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(
                    start = YankSpace.xl,
                    end = if (query.isNotEmpty()) YankSpace.xs else YankSpace.xl,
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
                        fontSize = 16.sp,
                        color = yankColors.secondaryInk,
                    )
                }
                BasicTextField(
                    value = query,
                    onValueChange = onQueryChange,
                    singleLine = true,
                    textStyle = TextStyle(
                        fontSize = 16.sp,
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
                    modifier = Modifier.size(48.dp),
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

@Composable
private fun ClipContextOverlay(
    clip: ClipEntity,
    repository: ClipRepository,
    syncConnected: Boolean,
    onDismiss: () -> Unit,
    onCopy: () -> Unit,
    onCopyPlain: () -> Unit,
    onTogglePin: () -> Unit,
    onEdit: () -> Unit,
    onShare: () -> Unit,
    onCreateShareLink: () -> Unit,
    onDelete: () -> Unit,
) {
    val yankColors = LocalYankColors.current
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

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.36f))
            .clickable(onClick = onDismiss)
            .padding(horizontal = YankSpace.xxxl),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            modifier = Modifier
                .widthIn(max = 320.dp)
                .fillMaxWidth()
                .clickable(enabled = false, onClick = {}),
            horizontalAlignment = Alignment.Start,
        ) {
            Surface(
                shape = RoundedCornerShape(YankRadius.lg),
                color = MaterialTheme.colorScheme.surface,
                shadowElevation = 8.dp,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    text = previewText,
                    fontSize = 16.sp,
                    lineHeight = 22.sp,
                    color = MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier
                        .heightIn(max = CONTEXT_OVERLAY_MAX_HEIGHT)
                        .verticalScroll(rememberScrollState())
                        .padding(YankSpace.xl),
                )
            }

            Spacer(modifier = Modifier.height(YankSpace.lg))

            Surface(
                shape = RoundedCornerShape(YankRadius.lg),
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                shadowElevation = 8.dp,
                modifier = Modifier.width(256.dp),
            ) {
                Column {
                    ContextMenuItem("Copy", Icons.Outlined.ContentCopy, onClick = onCopy)
                    if (clip.type == ClipRepository.TYPE_TEXT) {
                        ContextMenuItem("Copy as plain text", Icons.AutoMirrored.Outlined.Notes, onClick = onCopyPlain)
                    }
                    ContextMenuItem(if (clip.isPinned) "Unpin" else "Pin", Icons.Outlined.PushPin, onClick = onTogglePin)
                    if (clip.type == ClipRepository.TYPE_TEXT) {
                        ContextMenuItem("Edit", Icons.Outlined.Edit, onClick = onEdit)
                    }
                    ContextMenuItem("Share", Icons.Outlined.Share, onClick = onShare)
                    if (syncConnected) {
                        ContextMenuItem("Share link", Icons.Outlined.Link, onClick = onCreateShareLink)
                    }
                    HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline)
                    ContextMenuItem(
                        label = "Delete",
                        icon = Icons.Outlined.Delete,
                        tint = yankColors.danger,
                        onClick = onDelete,
                    )
                }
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
            .height(48.dp)
            .clickable(onClick = onClick)
            .padding(horizontal = YankSpace.xl),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            fontSize = 16.sp,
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
    val scope = rememberCoroutineScope()
    var selected by remember { mutableStateOf(ShareExpiryOption.ONE_DAY) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text("Create share link") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                for (option in ShareExpiryOption.entries) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(enabled = !busy) { selected = option }
                            .padding(vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        RadioButton(
                            selected = selected == option,
                            onClick = { if (!busy) selected = option },
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(option.label)
                    }
                }
                if (error != null) {
                    Text(
                        text = error.orEmpty(),
                        color = LocalYankColors.current.danger,
                        fontSize = 13.sp,
                        modifier = Modifier.padding(top = 8.dp),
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
                        !appLockManager.refreshLockState() && appLockManager.currentLockGeneration() == lockGeneration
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
private fun EmptyHistoryState(
    hasQuery: Boolean,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    Box(
        modifier = modifier,
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = if (hasQuery) "No matching clips" else "No clips yet",
            fontSize = 16.sp,
            color = yankColors.secondaryInk,
        )
    }
}
