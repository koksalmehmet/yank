// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ime

import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.inputmethodservice.InputMethodService
import android.os.Build
import android.util.Log
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.ViewCompositionStrategy
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.ViewModelStoreOwner
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.lifecycle.setViewTreeViewModelStoreOwner
import androidx.savedstate.SavedStateRegistry
import androidx.savedstate.SavedStateRegistryController
import androidx.savedstate.SavedStateRegistryOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import com.thepatientzero.yank.MainActivity
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.capture.CaptureResult
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.SnippetEntity
import com.thepatientzero.yank.ui.components.ClipPreview
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private const val IME_TAG = "YankIme"
private const val KEYBOARD_TILE_TEXT_LIMIT = 100_000

private enum class KeyboardFilter(val label: String) {
    ALL("All"),
    PINNED("Pinned"),
    LINKS("Links"),
    SNIPPETS("Snippets"),
}

class YankInputMethodService :
    InputMethodService(),
    LifecycleOwner,
    ViewModelStoreOwner,
    SavedStateRegistryOwner {

    private val lifecycleRegistry = LifecycleRegistry(this)
    private val savedStateController = SavedStateRegistryController.create(this)
    override val viewModelStore: ViewModelStore = ViewModelStore()
    override val lifecycle: Lifecycle get() = lifecycleRegistry
    override val savedStateRegistry: SavedStateRegistry get() = savedStateController.savedStateRegistry

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var clipboardListenerRegistered = false
    private var editorSessionGeneration = 0L
    private var pendingInsertJob: Job? = null

    private val app: YankApplication get() = application as YankApplication

    private val clipChangedListener = ClipboardManager.OnPrimaryClipChangedListener {
        captureClipboardFromIme()
    }

    override fun onCreate() {
        super.onCreate()
        savedStateController.performRestore(null)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_CREATE)
        registerClipboardListener()
        serviceScope.launch {
            app.appLockManager.isLocked.collect { locked ->
                if (locked) {
                    cancelPendingInsert()
                }
            }
        }
    }

    override fun onCreateInputView(): View {
        val decorView = window?.window?.decorView
        decorView?.setViewTreeLifecycleOwner(this)
        decorView?.setViewTreeViewModelStoreOwner(this)
        decorView?.setViewTreeSavedStateRegistryOwner(this)

        return ComposeView(this).apply {
            setViewTreeLifecycleOwner(this@YankInputMethodService)
            setViewTreeViewModelStoreOwner(this@YankInputMethodService)
            setViewTreeSavedStateRegistryOwner(this@YankInputMethodService)
            setViewCompositionStrategy(ViewCompositionStrategy.DisposeOnViewTreeLifecycleDestroyed)
            setContent {
                val settings by app.settingsStore.settings.collectAsState()
                val clips by app.clipRepository.observeLiveClips().collectAsState(initial = emptyList())
                val snippets by app.clipRepository.observeLiveSnippets().collectAsState(initial = emptyList())
                val lockFlow by app.appLockManager.isLocked.collectAsState()
                val pasteAuthorized by app.appLockManager.keyboardPasteAuthorized.collectAsState()
                val keyboardLocked = settings.appLockEnabled &&
                    !pasteAuthorized &&
                    (lockFlow || app.appLockManager.isKeyboardLocked())

                YankTheme(
                    accent = settings.accent,
                    useDynamicColor = settings.useDynamicColor,
                    hapticsEnabled = settings.hapticsEnabled,
                ) {
                    YankKeyboardContent(
                        isLocked = keyboardLocked,
                        clips = if (keyboardLocked) emptyList() else clips,
                        snippets = if (keyboardLocked) emptyList() else snippets,
                        repository = app.clipRepository,
                        onOpenYankToUnlock = { openYankToUnlock() },
                        onInsertClip = { clip ->
                            if (app.appLockManager.isKeyboardLocked()) return@YankKeyboardContent
                            val lockGen = app.appLockManager.currentLockGeneration()
                            val editorGen = editorSessionGeneration
                            val expectedPackage = currentInputEditorInfo?.packageName
                            val expectedInputType = currentInputEditorInfo?.inputType
                            val expectedFieldId = currentInputEditorInfo?.fieldId
                            pendingInsertJob?.cancel()
                            pendingInsertJob = serviceScope.launch {
                                val text = app.clipRepository.fullTextFor(clip).orEmpty()
                                val editor = currentInputEditorInfo
                                val stillValid = isActive &&
                                    !app.appLockManager.isKeyboardLocked() &&
                                    app.appLockManager.currentLockGeneration() == lockGen &&
                                    editorSessionGeneration == editorGen &&
                                    editor?.packageName == expectedPackage &&
                                    editor?.inputType == expectedInputType &&
                                    editor?.fieldId == expectedFieldId
                                if (stillValid && text.isNotEmpty()) {
                                    insertText(text)
                                }
                            }
                        },
                        onInsertText = { text ->
                            if (app.appLockManager.isKeyboardLocked()) return@YankKeyboardContent
                            insertText(text)
                        },
                        onSwitchKeyboard = { switchKeyboard() },
                        onDelete = { deleteBackward() },
                        onEnter = { pressEnter() },
                    )
                }
            }
        }
    }

    override fun onStartInput(attribute: EditorInfo?, restarting: Boolean) {
        super.onStartInput(attribute, restarting)
        app.appLockManager.onKeyboardEditorChanged(
            attribute?.packageName,
            attribute?.fieldId ?: 0,
            attribute?.inputType ?: 0,
            attribute?.imeOptions ?: 0,
        )
    }

    override fun onStartInputView(editorInfo: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(editorInfo, restarting)
        editorSessionGeneration += 1
        cancelPendingInsert()
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_START)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_RESUME)
        app.appLockManager.lockKeyboardIfNeeded()
        app.appLockManager.onKeyboardShown(
            editorInfo?.packageName,
            editorInfo?.fieldId ?: 0,
            editorInfo?.inputType ?: 0,
            editorInfo?.imeOptions ?: 0,
        )
        captureClipboardFromIme()
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        editorSessionGeneration += 1
        cancelPendingInsert()
        app.appLockManager.onKeyboardHidden()
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_PAUSE)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        super.onFinishInputView(finishingInput)
    }

    override fun onFinishInput() {
        app.appLockManager.onKeyboardHidden()
        super.onFinishInput()
    }

    override fun onDestroy() {
        editorSessionGeneration += 1
        cancelPendingInsert()
        unregisterClipboardListener()
        serviceScope.cancel()
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_DESTROY)
        viewModelStore.clear()
        super.onDestroy()
    }

    private fun cancelPendingInsert() {
        pendingInsertJob?.cancel()
        pendingInsertJob = null
    }

    private fun registerClipboardListener() {
        if (clipboardListenerRegistered) return
        val manager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        manager.addPrimaryClipChangedListener(clipChangedListener)
        clipboardListenerRegistered = true
    }

    private fun unregisterClipboardListener() {
        if (!clipboardListenerRegistered) return
        val manager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        manager.removePrimaryClipChangedListener(clipChangedListener)
        clipboardListenerRegistered = false
    }

    private fun captureClipboardFromIme() {
        serviceScope.launch {
            when (
                val result = ClipboardCapture.captureCurrentClipboard(
                    context = this@YankInputMethodService,
                    repository = app.clipRepository,
                    sourceLabel = "Keyboard",
                    retention = app.settingsStore.settings.value.retention,
                )
            ) {
                is CaptureResult.Saved -> app.syncEngine.requestBackgroundSync()
                is CaptureResult.FailedImageRead -> Log.w(IME_TAG, "IME image capture failed: ${result.reason}")
                else -> Unit
            }
        }
    }

    private fun insertText(text: String) {
        val connection = currentInputConnection ?: return
        connection.commitText(text, 1)
        app.appLockManager.revokeKeyboardPaste()
    }

    private fun openYankToUnlock() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra(MainActivity.EXTRA_UNLOCK_REQUEST, true)
        }
        startActivity(intent)
    }

    private fun switchKeyboard() {
        val switched = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            switchToPreviousInputMethod() || switchToNextInputMethod(false)
        } else {
            false
        }
        if (!switched) {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            imm?.showInputMethodPicker()
        }
    }

    private fun deleteBackward() {
        val ic = currentInputConnection ?: return
        val selected = ic.getSelectedText(0)
        if (!selected.isNullOrEmpty()) {
            ic.commitText("", 1)
        } else {
            ic.deleteSurroundingText(1, 0)
        }
    }

    private fun pressEnter() {
        val ic = currentInputConnection ?: return
        val handled = sendDefaultEditorAction(true)
        if (!handled) {
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_ENTER))
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_ENTER))
        }
    }
}

@Composable
private fun YankKeyboardContent(
    isLocked: Boolean,
    clips: List<ClipEntity>,
    snippets: List<SnippetEntity>,
    repository: ClipRepository,
    onOpenYankToUnlock: () -> Unit,
    onInsertClip: (ClipEntity) -> Unit,
    onInsertText: (String) -> Unit,
    onSwitchKeyboard: () -> Unit,
    onDelete: () -> Unit,
    onEnter: () -> Unit,
) {
    val view = LocalView.current
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var activeFilter by remember { mutableStateOf(KeyboardFilter.ALL) }

    val textClips = remember(clips) {
        clips.filter { it.type == ClipRepository.TYPE_TEXT && !it.textContent.isNullOrBlank() }
    }

    val displayedClips = remember(textClips, activeFilter) {
        when (activeFilter) {
            KeyboardFilter.ALL -> textClips
            KeyboardFilter.PINNED -> textClips.filter { it.isPinned }
            KeyboardFilter.LINKS -> textClips.filter { ClipRepository.classify(it).kind == ClipKind.LINK }
            KeyboardFilter.SNIPPETS -> emptyList()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(MaterialTheme.colorScheme.surfaceContainerLow)
            .navigationBarsPadding()
            .padding(horizontal = YankSpace.md, vertical = YankSpace.md),
    ) {
        if (isLocked) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(214.dp)
                    .padding(horizontal = 16.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
            ) {
                Icon(
                    imageVector = Icons.Outlined.Lock,
                    contentDescription = null,
                    tint = yankColors.secondaryInk,
                    modifier = Modifier.size(22.dp),
                )
                Spacer(modifier = Modifier.height(8.dp))
                Text(
                    text = "Open Yank to unlock",
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Spacer(modifier = Modifier.height(12.dp))
                Button(
                    onClick = onOpenYankToUnlock,
                    shape = RoundedCornerShape(YankRadius.md),
                    colors = ButtonDefaults.buttonColors(
                        containerColor = yankColors.accentFill,
                        contentColor = yankColors.onAccentFill,
                    ),
                    modifier = Modifier.heightIn(min = 48.dp),
                ) {
                    Text(text = "Open Yank", fontWeight = FontWeight.SemiBold)
                }
            }
        } else {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState())
                .padding(bottom = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            for (filter in KeyboardFilter.entries) {
                val selected = activeFilter == filter
                val bg = if (selected) {
                    yankColors.accentFill
                } else {
                    MaterialTheme.colorScheme.surface
                }
                val fg = if (selected) {
                    yankColors.onAccentFill
                } else {
                    MaterialTheme.colorScheme.onSurface
                }
                Box(
                    modifier = Modifier
                        .height(48.dp)
                        .clickable {
                            activeFilter = filter
                            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Box(
                        modifier = Modifier
                            .height(32.dp)
                            .clip(CircleShape)
                            .background(bg)
                            .padding(horizontal = YankSpace.lg),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = filter.label,
                            fontSize = 13.sp,
                            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                            color = fg,
                        )
                    }
                }
            }
        }

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(176.dp),
        ) {
            if (activeFilter == KeyboardFilter.SNIPPETS) {
                if (snippets.isEmpty()) {
                    KeyboardEmptyHint("No snippets yet")
                } else {
                    LazyVerticalGrid(
                        columns = GridCells.Fixed(2),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        contentPadding = PaddingValues(bottom = 2.dp),
                        modifier = Modifier.fillMaxSize(),
                    ) {
                        items(snippets, key = { it.id }) { snippet ->
                            KeyboardTile(
                                text = snippet.name.ifBlank { snippet.text },
                                isMono = false,
                                leading = null,
                                onClick = {
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                    onInsertText(snippet.text)
                                },
                            )
                        }
                    }
                }
            } else if (displayedClips.isEmpty()) {
                KeyboardEmptyHint("No clips")
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(2),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    contentPadding = PaddingValues(bottom = 2.dp),
                    modifier = Modifier.fillMaxSize(),
                ) {
                    items(displayedClips, key = { it.id }) { clip ->
                        val isCode = ClipRepository.classify(clip).kind == ClipKind.CODE
                        var label by remember(clip.id, clip.textContent, clip.textFilename) {
                            mutableStateOf(clip.textContent.orEmpty().trim())
                        }
                        if (clip.textFilename != null) {
                            LaunchedEffect(clip.id, clip.textFilename) {
                                val full = repository.fullTextFor(clip)?.trim().orEmpty()
                                if (full.isNotEmpty()) {
                                    label = if (full.length > KEYBOARD_TILE_TEXT_LIMIT) {
                                        full.take(KEYBOARD_TILE_TEXT_LIMIT)
                                    } else {
                                        full
                                    }
                                }
                            }
                        }
                        KeyboardTile(
                            text = label,
                            isMono = isCode,
                            leading = {
                                ClipPreview(
                                    clip = clip,
                                    repository = repository,
                                    size = 20.dp,
                                )
                            },
                            onClick = {
                                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                onInsertClip(clip)
                            },
                        )
                    }
                }
            }
        }
        }

        Spacer(modifier = Modifier.height(YankSpace.md))

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            KeyCapButton(
                icon = Icons.Outlined.Language,
                contentDescription = "Switch keyboard",
                minWidth = 48.dp,
                onClick = {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                    onSwitchKeyboard()
                },
            )
            Spacer(modifier = Modifier.weight(1f))
            KeyCapButton(
                icon = Icons.AutoMirrored.Outlined.Backspace,
                contentDescription = "Delete",
                minWidth = 52.dp,
                onClick = {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                    onDelete()
                },
            )
            KeyCapButton(
                icon = Icons.AutoMirrored.Outlined.KeyboardReturn,
                label = "Enter",
                contentDescription = "Enter",
                minWidth = 84.dp,
                onClick = {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                    onEnter()
                },
            )
        }
    }
}

@Composable
private fun KeyboardEmptyHint(message: String) {
    Box(
        modifier = Modifier.fillMaxSize(),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = message,
            fontSize = 14.sp,
            color = LocalYankColors.current.secondaryInk,
        )
    }
}

@Composable
private fun KeyboardTile(
    text: String,
    isMono: Boolean,
    leading: (@Composable () -> Unit)?,
    onClick: () -> Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    var pressed by remember { mutableStateOf(false) }
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) 0.96f else 1f,
        animationSpec = tween(durationMillis = 80),
        label = "tileScale",
    )

    Surface(
        shape = RoundedCornerShape(YankRadius.md),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .height(52.dp)
            .graphicsLayer {
                scaleX = scale
                scaleY = scale
            }
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) {
                        awaitFirstDown(requireUnconsumed = false)
                        pressed = true
                        waitForUpOrCancellation()
                        pressed = false
                    }
                }
            }
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            leading?.invoke()
            Text(
                text = text,
                fontSize = 13.sp,
                lineHeight = 16.sp,
                fontFamily = if (isMono) FontFamily.Monospace else FontFamily.SansSerif,
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

@Composable
private fun KeyCapButton(
    icon: ImageVector,
    contentDescription: String,
    minWidth: androidx.compose.ui.unit.Dp,
    label: String? = null,
    onClick: () -> Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    var pressed by remember { mutableStateOf(false) }
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) 0.93f else 1f,
        animationSpec = tween(durationMillis = 70),
        label = "keyScale",
    )

    Surface(
        shape = RoundedCornerShape(YankRadius.md),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 1.dp,
        modifier = Modifier
            .height(48.dp)
            .widthIn(min = minWidth)
            .graphicsLayer {
                scaleX = scale
                scaleY = scale
            }
            .pointerInput(Unit) {
                awaitPointerEventScope {
                    while (true) {
                        awaitFirstDown(requireUnconsumed = false)
                        pressed = true
                        waitForUpOrCancellation()
                        pressed = false
                    }
                }
            }
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = contentDescription,
                tint = MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.size(18.dp),
            )
            if (label != null) {
                Spacer(modifier = Modifier.width(6.dp))
                Text(
                    text = label,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Medium,
                    color = MaterialTheme.colorScheme.onSurface,
                )
            }
        }
    }
}
