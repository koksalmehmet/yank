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
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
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
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilterChipDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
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
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.ViewCompositionStrategy
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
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
import com.thepatientzero.yank.data.SnippetExpansion
import com.thepatientzero.yank.data.SnippetTemplate
import com.thepatientzero.yank.ui.components.ClipPreview
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankTypeScale
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val IME_TAG = "YankIme"
private const val KEYBOARD_TILE_TEXT_LIMIT = 100_000
private const val DELETE_REPEAT_INITIAL_DELAY_MS = 400L
private const val DELETE_REPEAT_INTERVAL_MS = 55L
private const val TILE_FLASH_DURATION_MS = 220L
private const val TILE_FLASH_ALPHA = 0.24f
private const val ERROR_BANNER_DURATION_MS = 3000L

private sealed interface SnippetClipboardResult {
    data class Available(val text: String) : SnippetClipboardResult
    data class Unavailable(val message: String) : SnippetClipboardResult
}

private enum class SnippetInsertOutcome {
    INSERTED,
    INSERTED_WITHOUT_CURSOR_PLACEMENT,
    FAILED,
}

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

    private val app: YankApplication get() = requireNotNull(application as? YankApplication)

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
                        onInsertClip = { clip, onResult ->
                            if (app.appLockManager.isKeyboardLocked()) return@YankKeyboardContent
                            val lockGen = app.appLockManager.currentLockGeneration()
                            val editorGen = editorSessionGeneration
                            val expectedPackage = currentInputEditorInfo?.packageName
                            val expectedInputType = currentInputEditorInfo?.inputType
                            val expectedFieldId = currentInputEditorInfo?.fieldId
                            pendingInsertJob?.cancel()
                            pendingInsertJob = serviceScope.launch {
                                val text = app.clipRepository.fullTextFor(clip).orEmpty()
                                if (isInsertSessionValid(lockGen, editorGen, expectedPackage, expectedInputType, expectedFieldId) &&
                                    text.isNotEmpty()
                                ) {
                                    if (insertText(text)) {
                                        onResult(true, null)
                                    } else {
                                        Log.w(IME_TAG, "InputConnection rejected clip text commit")
                                        onResult(false, "Could not insert clip")
                                    }
                                }
                            }
                        },
                        onInsertSnippet = { snippet, onResult ->
                            if (app.appLockManager.isKeyboardLocked()) return@YankKeyboardContent
                            val lockGen = app.appLockManager.currentLockGeneration()
                            val editorGen = editorSessionGeneration
                            val expectedPackage = currentInputEditorInfo?.packageName
                            val expectedInputType = currentInputEditorInfo?.inputType
                            val expectedFieldId = currentInputEditorInfo?.fieldId
                            pendingInsertJob?.cancel()
                            pendingInsertJob = serviceScope.launch {
                                val template = SnippetTemplate(snippet.text)
                                val clipboardValue = if (template.usesClipboard) {
                                    when (val resolved = resolveClipboardForSnippet()) {
                                        is SnippetClipboardResult.Available -> resolved.text
                                        is SnippetClipboardResult.Unavailable -> {
                                            if (isInsertSessionValid(lockGen, editorGen, expectedPackage, expectedInputType, expectedFieldId)) {
                                                onResult(false, resolved.message)
                                            }
                                            return@launch
                                        }
                                    }
                                } else {
                                    ""
                                }
                                val expansion = template.expand(clipboard = clipboardValue)
                                if (isInsertSessionValid(lockGen, editorGen, expectedPackage, expectedInputType, expectedFieldId) &&
                                    expansion.fullText.isNotEmpty()
                                ) {
                                    when (insertExpansion(expansion)) {
                                        SnippetInsertOutcome.INSERTED -> onResult(true, null)
                                        SnippetInsertOutcome.INSERTED_WITHOUT_CURSOR_PLACEMENT -> {
                                            Log.w(IME_TAG, "Snippet inserted, but cursor position could not be placed")
                                            onResult(false, "Snippet inserted; cursor could not be placed")
                                        }
                                        SnippetInsertOutcome.FAILED -> {
                                            Log.w(IME_TAG, "InputConnection rejected snippet text commit")
                                            onResult(false, "Could not insert snippet")
                                        }
                                    }
                                }
                            }
                        },
                        onSwitchKeyboard = { switchKeyboard() },
                        onDelete = { deleteBackward() },
                        onEnter = { pressEnter() },
                    )
                }
            }
        }
    }

    private fun CoroutineScope.isInsertSessionValid(
        lockGen: Long,
        editorGen: Long,
        expectedPackage: String?,
        expectedInputType: Int?,
        expectedFieldId: Int?,
    ): Boolean {
        val editor = currentInputEditorInfo
        return isActive &&
            !app.appLockManager.isKeyboardLocked() &&
            app.appLockManager.currentLockGeneration() == lockGen &&
            editorSessionGeneration == editorGen &&
            editor?.packageName == expectedPackage &&
            editor?.inputType == expectedInputType &&
            editor?.fieldId == expectedFieldId
    }

    private suspend fun resolveClipboardForSnippet(): SnippetClipboardResult {
        val manager = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            ?: return SnippetClipboardResult.Unavailable("Current clipboard item is unavailable")
        val primary = manager.primaryClip
        if (primary == null || primary.itemCount == 0 || ClipboardCapture.isSensitive(primary.description)) {
            return SnippetClipboardResult.Unavailable("Current clipboard item is unavailable")
        }
        val coerced = try {
            withContext(Dispatchers.IO) {
                primary.getItemAt(0).coerceToText(this@YankInputMethodService)?.toString()?.trimEnd('\u0000')
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            Log.w(IME_TAG, "Unable to read clipboard for snippet: ${error.message}", error)
            null
        }
        return if (!coerced.isNullOrEmpty()) {
            SnippetClipboardResult.Available(coerced)
        } else {
            SnippetClipboardResult.Unavailable("Current clipboard item is unavailable")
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
        val currentSettings = app.settingsStore.settings.value
        if (currentSettings.capturePaused) return
        serviceScope.launch {
            val refreshed = app.settingsStore.settings.value
            if (refreshed.capturePaused) return@launch
            when (
                val result = ClipboardCapture.captureCurrentClipboard(
                    context = this@YankInputMethodService,
                    repository = app.clipRepository,
                    sourceLabel = "Keyboard",
                    retention = refreshed.retention,
                    historyLimit = refreshed.historyLimit,
                )
            ) {
                is CaptureResult.Saved -> app.syncEngine.requestBackgroundSync()
                is CaptureResult.FailedImageRead -> Log.w(IME_TAG, "IME image capture failed: ${result.reason}")
                else -> Unit
            }
        }
    }

    private fun insertText(text: String): Boolean {
        val connection = currentInputConnection ?: return false
        val committed = connection.commitText(text, 1)
        if (committed) {
            app.appLockManager.revokeKeyboardPaste()
        }
        return committed
    }

    private fun insertExpansion(expansion: SnippetExpansion): SnippetInsertOutcome {
        val connection = currentInputConnection ?: return SnippetInsertOutcome.FAILED
        val committed = when {
            expansion.afterCursor.isEmpty() -> connection.commitText(expansion.beforeCursor, 1)
            expansion.beforeCursor.isEmpty() -> connection.commitText(expansion.afterCursor, 0)
            else -> connection.commitText(expansion.fullText, 1)
        }
        if (!committed) return SnippetInsertOutcome.FAILED
        app.appLockManager.revokeKeyboardPaste()
        if (expansion.beforeCursor.isNotEmpty() && expansion.afterCursor.isNotEmpty()) {
            if (!placeCursorBeforeSuffix(connection, expansion.afterCursor)) {
                return SnippetInsertOutcome.INSERTED_WITHOUT_CURSOR_PLACEMENT
            }
        }
        return SnippetInsertOutcome.INSERTED
    }

    private fun placeCursorBeforeSuffix(connection: InputConnection, suffix: String): Boolean {
        if (suffix.isEmpty()) return true
        val request = ExtractedTextRequest()
        val doubled = suffix.length.toLong() * 2L
        request.hintMaxChars = if (doubled > Int.MAX_VALUE) Int.MAX_VALUE else doubled.toInt()
        request.hintMaxLines = suffix.count { it == '\n' } + 1
        val extracted = connection.getExtractedText(request, 0) ?: return false
        val selection = extracted.selectionEnd
        if (extracted.selectionStart != selection || selection < suffix.length) return false
        val text = extracted.text ?: return false
        val suffixStart = selection - suffix.length
        if (suffixStart < 0 || selection > text.length) return false
        if (text.subSequence(suffixStart, selection).toString() != suffix) return false
        val absolute = extracted.startOffset + suffixStart
        return connection.setSelection(absolute, absolute)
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
    onInsertClip: (ClipEntity, (Boolean, String?) -> Unit) -> Unit,
    onInsertSnippet: (SnippetEntity, (Boolean, String?) -> Unit) -> Unit,
    onSwitchKeyboard: () -> Unit,
    onDelete: () -> Unit,
    onEnter: () -> Unit,
) {
    val view = LocalView.current
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var activeFilter by remember { mutableStateOf(KeyboardFilter.ALL) }
    var flashedTileKey by remember { mutableStateOf<String?>(null) }
    var flashNonce by remember { mutableIntStateOf(0) }
    var statusError by remember { mutableStateOf<String?>(null) }
    var statusErrorNonce by remember { mutableIntStateOf(0) }

    LaunchedEffect(flashNonce) {
        if (flashNonce > 0) {
            delay(TILE_FLASH_DURATION_MS)
            flashedTileKey = null
        }
    }

    LaunchedEffect(statusErrorNonce) {
        if (statusErrorNonce > 0) {
            delay(ERROR_BANNER_DURATION_MS)
            statusError = null
        }
    }

    fun triggerFlash(tileKey: String) {
        statusError = null
        flashedTileKey = tileKey
        flashNonce += 1
        performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
    }

    fun showError(message: String) {
        statusError = message
        statusErrorNonce += 1
        performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
    }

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
            .background(MaterialTheme.colorScheme.surface)
            .navigationBarsPadding()
            .padding(horizontal = YankSpace.md, vertical = YankSpace.md),
    ) {
        if (flashedTileKey != null) {
            Box(
                modifier = Modifier
                    .size(0.dp)
                    .semantics {
                        liveRegion = LiveRegionMode.Polite
                        contentDescription = "Inserted"
                    },
            )
        }

        if (isLocked) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(214.dp)
                    .padding(horizontal = YankSpace.xl),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
            ) {
                Icon(
                    imageVector = Icons.Outlined.Lock,
                    contentDescription = null,
                    tint = yankColors.secondaryInk,
                    modifier = Modifier.size(22.dp),
                )
                Spacer(modifier = Modifier.height(YankSpace.md))
                Text(
                    text = "Open Yank to unlock",
                    fontSize = YankTypeScale.title,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Spacer(modifier = Modifier.height(YankSpace.lg))
                Button(
                    onClick = onOpenYankToUnlock,
                    shape = RoundedCornerShape(YankRadius.md),
                    colors = ButtonDefaults.buttonColors(
                        containerColor = yankColors.accentFill,
                        contentColor = yankColors.onAccentFill,
                    ),
                    modifier = Modifier.heightIn(min = YankControlTarget.touch),
                ) {
                    Text(text = "Open Yank", fontWeight = FontWeight.SemiBold)
                }
            }
        } else {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
                    .padding(bottom = YankSpace.sm),
                horizontalArrangement = Arrangement.spacedBy(YankSpace.sm),
            ) {
                for (filter in KeyboardFilter.entries) {
                    val selected = activeFilter == filter
                    FilterChip(
                        selected = selected,
                        onClick = {
                            activeFilter = filter
                            statusError = null
                            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                        },
                        label = {
                            Text(
                                text = filter.label,
                                fontSize = YankTypeScale.body,
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                            )
                        },
                        shape = CircleShape,
                        border = null,
                        colors = FilterChipDefaults.filterChipColors(
                            containerColor = yankColors.surfaceRaised,
                            labelColor = MaterialTheme.colorScheme.onSurface,
                            selectedContainerColor = yankColors.accentFill,
                            selectedLabelColor = yankColors.onAccentFill,
                        ),
                    )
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
                            verticalArrangement = Arrangement.spacedBy(YankSpace.sm),
                            horizontalArrangement = Arrangement.spacedBy(YankSpace.sm),
                            contentPadding = PaddingValues(bottom = YankSpace.xxs),
                            modifier = Modifier.fillMaxSize(),
                        ) {
                            items(snippets, key = { it.id }) { snippet ->
                                val tileKey = "snippet_${snippet.id}"
                                KeyboardTile(
                                    text = snippet.name.ifBlank { snippet.text },
                                    caption = snippet.keyword?.takeIf { it.isNotBlank() },
                                    isMono = false,
                                    flashed = flashedTileKey == tileKey,
                                    leading = null,
                                    onClick = {
                                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                        onInsertSnippet(snippet) { ok, error ->
                                            if (ok) {
                                                triggerFlash(tileKey)
                                            } else if (error != null) {
                                                showError(error)
                                            }
                                        }
                                    },
                                )
                            }
                        }
                    }
                } else if (displayedClips.isEmpty()) {
                    val emptyMessage = when (activeFilter) {
                        KeyboardFilter.PINNED -> "No pinned text clips"
                        KeyboardFilter.LINKS -> "No copied links yet"
                        KeyboardFilter.ALL -> if (clips.isNotEmpty()) {
                            "Only image clips saved — open Yank to share images"
                        } else {
                            "Copy text to see it here"
                        }
                        KeyboardFilter.SNIPPETS -> "No snippets yet"
                    }
                    KeyboardEmptyHint(emptyMessage)
                } else {
                    LazyVerticalGrid(
                        columns = GridCells.Fixed(2),
                        verticalArrangement = Arrangement.spacedBy(YankSpace.sm),
                        horizontalArrangement = Arrangement.spacedBy(YankSpace.sm),
                        contentPadding = PaddingValues(bottom = YankSpace.xxs),
                        modifier = Modifier.fillMaxSize(),
                    ) {
                        items(displayedClips, key = { it.id }) { clip ->
                            val isCode = ClipRepository.classify(clip).kind == ClipKind.CODE
                            val ageLabel = remember(clip.id, clip.timestampMs) {
                                ClipRepository.compactAge(clip.timestampMs)
                            }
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
                            val tileKey = "clip_${clip.id}"
                            KeyboardTile(
                                text = label,
                                caption = ageLabel,
                                isMono = isCode,
                                flashed = flashedTileKey == tileKey,
                                leading = {
                                    ClipPreview(
                                        clip = clip,
                                        repository = repository,
                                        size = 20.dp,
                                    )
                                },
                                onClick = {
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                    onInsertClip(clip) { ok, error ->
                                        if (ok) {
                                            triggerFlash(tileKey)
                                        } else if (error != null) {
                                            showError(error)
                                        }
                                    }
                                },
                            )
                        }
                    }
                }
                val errorText = statusError
                if (errorText != null) {
                    Surface(
                        shape = RoundedCornerShape(YankRadius.md),
                        color = MaterialTheme.colorScheme.surfaceContainerHighest,
                        tonalElevation = 2.dp,
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .padding(horizontal = YankSpace.sm, vertical = YankSpace.xs)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                    ) {
                        Text(
                            text = errorText,
                            fontSize = YankTypeScale.body,
                            fontWeight = FontWeight.Medium,
                            color = yankColors.danger,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(horizontal = YankSpace.md, vertical = YankSpace.xs),
                        )
                    }
                }
            }
        }

        Spacer(modifier = Modifier.height(YankSpace.md))

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.md),
        ) {
            KeyCapButton(
                icon = Icons.Outlined.Language,
                contentDescription = "Switch keyboard",
                minWidth = YankControlTarget.touch,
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
                repeatOnHold = true,
                onClick = {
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
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = YankSpace.xl),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = message,
            fontSize = YankTypeScale.input,
            color = LocalYankColors.current.secondaryInk,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun KeyboardTile(
    text: String,
    caption: String?,
    isMono: Boolean,
    flashed: Boolean,
    leading: (@Composable () -> Unit)?,
    onClick: () -> Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    val yankColors = LocalYankColors.current
    var pressed by remember { mutableStateOf(false) }
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) 0.96f else 1f,
        animationSpec = if (reduceMotion) snap() else tween(durationMillis = YankMotion.INSTANT_MS),
        label = "tileScale",
    )
    val targetBg = if (flashed) {
        yankColors.accentFill.copy(alpha = TILE_FLASH_ALPHA)
    } else {
        yankColors.surfaceRaised
    }
    val tileBg by animateColorAsState(
        targetValue = targetBg,
        animationSpec = if (reduceMotion) snap() else tween(durationMillis = YankMotion.QUICK_MS),
        label = "tileFlash",
    )

    Surface(
        shape = RoundedCornerShape(YankRadius.md),
        color = tileBg,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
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
                .padding(horizontal = YankSpace.md, vertical = YankSpace.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.sm),
        ) {
            leading?.invoke()
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(YankSpace.xxs),
            ) {
                Text(
                    text = text,
                    fontSize = YankTypeScale.body,
                    lineHeight = YankTypeScale.title,
                    fontFamily = if (isMono) FontFamily.Monospace else FontFamily.SansSerif,
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = if (caption != null) 1 else 2,
                    overflow = TextOverflow.Ellipsis,
                )
                if (caption != null) {
                    Text(
                        text = caption,
                        fontSize = YankTypeScale.caption,
                        lineHeight = YankTypeScale.body,
                        color = yankColors.secondaryInk,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

@Composable
private fun KeyCapButton(
    icon: ImageVector,
    contentDescription: String,
    minWidth: Dp,
    label: String? = null,
    repeatOnHold: Boolean = false,
    onClick: () -> Unit,
) {
    val view = LocalView.current
    val hapticsEnabled = LocalHapticsEnabled.current
    val reduceMotion = LocalReduceMotion.current
    val scope = rememberCoroutineScope()
    var pressed by remember { mutableStateOf(false) }
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) 0.94f else 1f,
        animationSpec = if (reduceMotion) snap() else tween(durationMillis = YankMotion.INSTANT_MS),
        label = "keyScale",
    )

    val interactionModifier = if (repeatOnHold) {
        Modifier
            .pointerInput(onClick, hapticsEnabled) {
                awaitPointerEventScope {
                    while (true) {
                        awaitFirstDown(requireUnconsumed = false)
                        pressed = true
                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                        onClick()
                        val repeatJob = scope.launch {
                            delay(DELETE_REPEAT_INITIAL_DELAY_MS)
                            while (isActive) {
                                onClick()
                                delay(DELETE_REPEAT_INTERVAL_MS)
                            }
                        }
                        waitForUpOrCancellation()
                        repeatJob.cancel()
                        pressed = false
                    }
                }
            }
            .semantics {
                role = Role.Button
                this.contentDescription = contentDescription
                onClick {
                    onClick()
                    true
                }
            }
    } else {
        Modifier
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
            .clickable(onClick = onClick)
    }

    Surface(
        shape = RoundedCornerShape(YankRadius.md),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 1.dp,
        modifier = Modifier
            .heightIn(min = YankControlTarget.touch)
            .widthIn(min = minWidth)
            .graphicsLayer {
                scaleX = scale
                scaleY = scale
            }
            .then(interactionModifier),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = YankSpace.lg, vertical = YankSpace.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = if (repeatOnHold) null else contentDescription,
                tint = MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.size(18.dp),
            )
            if (label != null) {
                Spacer(modifier = Modifier.width(YankSpace.sm))
                Text(
                    text = label,
                    fontSize = YankTypeScale.input,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface,
                )
            }
        }
    }
}
