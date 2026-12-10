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
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.automirrored.outlined.KeyboardReturn
import androidx.compose.material.icons.outlined.Abc
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.HorizontalDivider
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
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
import com.thepatientzero.yank.data.QuicklinkEntity
import com.thepatientzero.yank.data.SnippetEntity
import com.thepatientzero.yank.data.SnippetExpansion
import com.thepatientzero.yank.data.SnippetTemplate
import com.thepatientzero.yank.data.snippetKeywordLabel
import com.thepatientzero.yank.ime.typing.CLIP_TAB_LABELS
import com.thepatientzero.yank.ime.typing.TypingController
import com.thepatientzero.yank.ime.typing.TypingKeyboardPanel
import com.thepatientzero.yank.ime.typing.TypingLanguage
import com.thepatientzero.yank.ime.typing.TypingLanguages
import com.thepatientzero.yank.ime.typing.TypingLexicon
import com.thepatientzero.yank.speech.DictationSession
import com.thepatientzero.yank.sync.SyncDeviceEntry
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.sync.TypedTextPath
import com.thepatientzero.yank.ui.components.YankAppTile
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankKeyCap
import com.thepatientzero.yank.ui.components.YankKeyboardBar
import com.thepatientzero.yank.ui.components.YankSegmented
import com.thepatientzero.yank.ui.speech.typeOnComputers
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import com.thepatientzero.yank.ui.theme.yankCardShadow
import java.io.IOException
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

/** The computers dictated words can be sent to: none while sync is off. */
private fun pairedComputers(state: SyncUiState): List<SyncDeviceEntry> =
    if (state.connected) typeOnComputers(state.devices) else emptyList()
private const val DELETE_REPEAT_INITIAL_DELAY_MS = 400L
private const val DELETE_REPEAT_INTERVAL_MS = 55L
private const val ROW_FLASH_DURATION_MS = 220L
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
    private var typingVisible by mutableStateOf(true)
    private var clipsTab by mutableIntStateOf(RECENT_TAB)

    /** The computer dictated words go to, by device id; null types on this phone. */
    private var dictationDestinationId by mutableStateOf<String?>(null)
    private var lanBrowsing = false
    private var inputViewActive = false

    @Volatile
    private var lexicon: TypingLexicon? = null
    private var lexiconJob: Job? = null
    private val typingLanguages: TypingLanguages by lazy { TypingLanguages(this) }
    private val typing: TypingController by lazy {
        TypingController(
            lexicon = { lexicon },
            languages = typingLanguages,
            onLanguageChanged = { language -> loadLexicon(language) },
            learned = app.learnedWords,
            connection = { currentInputConnection },
            editor = { currentInputEditorInfo },
            pressEnter = { pressEnter() },
            deleteOne = { deleteBackward() },
        )
    }
    private val dictation: DictationSession by lazy {
        DictationSession(
            context = this,
            speech = app.speech,
            scope = serviceScope,
            packageName = { currentInputEditorInfo?.packageName },
            editorGeneration = { editorSessionGeneration },
            deliver = { text -> deliverDictation(text) },
        )
    }

    /** Reads the word data of [language] in the background; until it is there the keyboard suggests nothing. */
    private fun loadLexicon(language: TypingLanguage) {
        lexiconJob?.cancel()
        lexicon = null
        lexiconJob = serviceScope.launch(Dispatchers.IO) {
            val loaded = try {
                TypingLexicon.load(assets, language)
            } catch (error: IOException) {
                Log.w(IME_TAG, "The ${language.label} word model could not be read: ${error.message}")
                null
            } catch (error: IllegalArgumentException) {
                Log.w(IME_TAG, "The ${language.label} word model is not one this build reads: ${error.message}")
                null
            }
            if (isActive) lexicon = loaded
        }
    }

    private val app: YankApplication get() = requireNotNull(application as? YankApplication)

    private val clipChangedListener = ClipboardManager.OnPrimaryClipChangedListener {
        captureClipboardFromIme()
    }

    override fun onCreate() {
        super.onCreate()
        savedStateController.performRestore(null)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_CREATE)
        registerClipboardListener()
        loadLexicon(typingLanguages.current())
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
                val quicklinks by app.clipRepository.observeLiveQuicklinks().collectAsState(initial = emptyList())
                val syncState by app.syncEngine.state.collectAsState()
                val computers = remember(syncState.connected, syncState.devices) { pairedComputers(syncState) }
                LaunchedEffect(computers) { if (inputViewActive) startLanBrowse() }
                val lockFlow by app.appLockManager.isLocked.collectAsState()
                val pasteAuthorized by app.appLockManager.keyboardPasteAuthorized.collectAsState()
                val keyboardLocked = settings.appLockEnabled &&
                    !pasteAuthorized &&
                    (lockFlow || app.appLockManager.isKeyboardLocked())

                YankTheme {
                    if (typingVisible) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(LocalYankColors.current.keyboardBackground)
                                .navigationBarsPadding(),
                        ) {
                            TypingKeyboardPanel(
                                typing = typing,
                                dictation = dictation,
                                computers = computers,
                                destinationId = dictationDestinationId,
                                onChooseDestination = { dictationDestinationId = it },
                                onShowClips = { tab ->
                                    dictation.cancel()
                                    clipsTab = tab
                                    typingVisible = false
                                },
                                onSwitchKeyboard = { switchKeyboard() },
                                onOpenSetup = { openYankToDictate() },
                            )
                        }
                    } else YankKeyboardContent(
                        isLocked = keyboardLocked,
                        initialTab = clipsTab,
                        clips = if (keyboardLocked) emptyList() else clips,
                        snippets = if (keyboardLocked) emptyList() else snippets,
                        quicklinks = if (keyboardLocked) emptyList() else quicklinks,
                        repository = app.clipRepository,
                        onOpenYankToUnlock = { openYankToUnlock() },
                        deviceName = app.clipRepository.deviceName,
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
                        onInsertSaved = { template, onResult ->
                            if (app.appLockManager.isKeyboardLocked()) return@YankKeyboardContent
                            val lockGen = app.appLockManager.currentLockGeneration()
                            val editorGen = editorSessionGeneration
                            val expectedPackage = currentInputEditorInfo?.packageName
                            val expectedInputType = currentInputEditorInfo?.inputType
                            val expectedFieldId = currentInputEditorInfo?.fieldId
                            pendingInsertJob?.cancel()
                            pendingInsertJob = serviceScope.launch {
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
                        onShowTyping = { typingVisible = true },
                        onDelete = { deleteBackward() },
                        onEnter = { pressEnter() },
                    )
                }
            }
        }
    }

    private fun openYankToDictate() {
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            putExtra(MainActivity.EXTRA_OPEN_DICTATION, true)
        }
        startActivity(intent)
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
        typing.start(editorInfo)
        inputViewActive = true
        startLanBrowse()
        typingVisible = true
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

    override fun onUpdateSelection(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        typing.selectionChanged(candidatesStart, candidatesEnd, newSelStart, newSelEnd)
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        editorSessionGeneration += 1
        cancelPendingInsert()
        dictation.cancel()
        inputViewActive = false
        stopLanBrowse()
        typing.finish()
        app.appLockManager.onKeyboardHidden()
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_PAUSE)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
        super.onFinishInputView(finishingInput)
    }

    override fun onFinishInput() {
        app.appLockManager.onKeyboardHidden()
        super.onFinishInput()
    }

    private fun startLanBrowse() {
        if (lanBrowsing || pairedComputers(app.syncEngine.state.value).isEmpty()) return
        lanBrowsing = true
        app.syncEngine.startLanBrowse()
    }

    private fun stopLanBrowse() {
        if (!lanBrowsing) return
        lanBrowsing = false
        app.syncEngine.stopLanBrowse()
    }

    override fun onDestroy() {
        stopLanBrowse()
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
                    forgetSensitive = refreshed.forgetSensitive,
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

    /** Sends dictated words to the chosen computer, or types them here when none is chosen or it is no longer paired. */
    private suspend fun deliverDictation(text: String): Boolean {
        val computer = pairedComputers(app.syncEngine.state.value).firstOrNull { it.idHex == dictationDestinationId }
            ?: return insertDictation(text)
        return app.syncEngine.sendTypedText(computer.idHex, text) != TypedTextPath.NotSent
    }

    private fun insertDictation(text: String): Boolean {
        val connection = currentInputConnection ?: return false
        typing.finishForInsert()
        val committed = connection.commitText("$text ", 1)
        if (committed) typing.inserted()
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

private const val RECENT_TAB = 0
private const val SAVED_TAB = 1
private val KEYBOARD_LIST_HEIGHT = YankControlTarget.keyboardRow * 5
private val KEYBOARD_EDGE = YankSpace.s2
private val KEY_MIN_WIDTH = 50.dp
private val TYPING_KEY_WIDTH = 60.dp
private val RETURN_KEY_WIDTH = 88.dp
private val KEY_ICON = 20.dp
private val ROW_META_WIDTH = 148.dp
private val KEY_GAP = 6.dp

private sealed interface KeyboardItem {
    val key: String
    val title: String

    data class Clip(val clip: ClipEntity) : KeyboardItem {
        override val key: String = "clip_${clip.id}"
        override val title: String = ClipRepository.displayTitle(clip)
    }

    data class Snippet(val snippet: SnippetEntity) : KeyboardItem {
        override val key: String = "snippet_${snippet.id}"
        override val title: String = snippet.name.ifBlank { snippet.text.lineSequence().firstOrNull().orEmpty() }
    }

    data class Link(val link: QuicklinkEntity) : KeyboardItem {
        override val key: String = "link_${link.id}"
        override val title: String = link.name.ifBlank { link.address }
    }
}

@Composable
private fun YankKeyboardContent(
    isLocked: Boolean,
    initialTab: Int,
    clips: List<ClipEntity>,
    snippets: List<SnippetEntity>,
    quicklinks: List<QuicklinkEntity>,
    repository: ClipRepository,
    deviceName: String,
    onOpenYankToUnlock: () -> Unit,
    onInsertClip: (ClipEntity, (Boolean, String?) -> Unit) -> Unit,
    onInsertSaved: (SnippetTemplate, (Boolean, String?) -> Unit) -> Unit,
    onSwitchKeyboard: () -> Unit,
    onShowTyping: () -> Unit,
    onDelete: () -> Unit,
    onEnter: () -> Unit,
) {
    val view = LocalView.current
    val colors = LocalYankColors.current

    var tab by remember { mutableIntStateOf(initialTab) }
    var flashedKey by remember { mutableStateOf<String?>(null) }
    var flashNonce by remember { mutableIntStateOf(0) }
    var statusError by remember { mutableStateOf<String?>(null) }
    var statusErrorNonce by remember { mutableIntStateOf(0) }

    LaunchedEffect(flashNonce) {
        if (flashNonce > 0) {
            delay(ROW_FLASH_DURATION_MS)
            flashedKey = null
        }
    }

    LaunchedEffect(statusErrorNonce) {
        if (statusErrorNonce > 0) {
            delay(ERROR_BANNER_DURATION_MS)
            statusError = null
        }
    }

    fun flash(key: String) {
        statusError = null
        flashedKey = key
        flashNonce += 1
        performYankHaptic(view, YankHaptic.CONFIRM)
    }

    fun showError(message: String) {
        statusError = message
        statusErrorNonce += 1
        performYankHaptic(view, YankHaptic.REJECT)
    }

    val textClips = remember(clips) {
        clips.filter { it.type == ClipRepository.TYPE_TEXT && !it.textContent.isNullOrBlank() }
    }
    val recentItems = remember(textClips) { textClips.map<ClipEntity, KeyboardItem> { KeyboardItem.Clip(it) } }
    val savedItems = remember(textClips, snippets, quicklinks) {
        val fromSnippets: List<KeyboardItem> = snippets.map { KeyboardItem.Snippet(it) }
        val fromLinks: List<KeyboardItem> = quicklinks.map { KeyboardItem.Link(it) }
        val fromClips: List<KeyboardItem> = textClips.filter { it.isPinned }.map { KeyboardItem.Clip(it) }
        (fromSnippets + fromLinks + fromClips).sortedBy { it.title.lowercase() }
    }
    val items = if (tab == SAVED_TAB) savedItems else recentItems

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(colors.keyboardBackground)
            .navigationBarsPadding()
            .padding(top = KEYBOARD_EDGE),
    ) {
        if (flashedKey != null) {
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
                    .height(KEYBOARD_LIST_HEIGHT)
                    .padding(horizontal = YankSpace.s4),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.Center,
            ) {
                Icon(
                    imageVector = Icons.Outlined.Lock,
                    contentDescription = null,
                    tint = colors.text2,
                    modifier = Modifier.size(KEY_ICON),
                )
                Spacer(modifier = Modifier.height(YankSpace.s2))
                Text(
                    text = "Open Yank to unlock",
                    fontSize = YankType.body,
                    fontWeight = FontWeight.Bold,
                )
                Spacer(modifier = Modifier.height(YankSpace.s3))
                YankButton(onClick = onOpenYankToUnlock) {
                    Text(text = "Open Yank")
                }
            }
        } else {
            YankKeyboardBar(modifier = Modifier.padding(start = KEYBOARD_EDGE, end = KEYBOARD_EDGE, bottom = KEYBOARD_EDGE)) {
                YankAppTile(small = true)
                YankSegmented(
                    options = CLIP_TAB_LABELS,
                    selectedIndex = tab,
                    onSelect = {
                        tab = it
                        statusError = null
                        performYankHaptic(view, YankHaptic.TAP)
                    },
                    modifier = Modifier.weight(1f),
                )
            }
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = KEYBOARD_EDGE)
                    .height(KEYBOARD_LIST_HEIGHT)
                    .yankCardShadow()
                    .clip(RoundedCornerShape(YankRadius.card))
                    .background(colors.card),
            ) {
                if (items.isEmpty()) {
                    KeyboardEmptyHint(
                        if (tab == SAVED_TAB) {
                            "Save a clip. It shows up here."
                        } else if (clips.isNotEmpty()) {
                            "Only images so far. Open Yank to use them."
                        } else {
                            "Copy something. It shows up here."
                        },
                    )
                } else {
                    LazyColumn(modifier = Modifier.fillMaxSize()) {
                        itemsIndexed(items, key = { _, item -> item.key }) { index, item ->
                            val isCode = item is KeyboardItem.Clip &&
                                ClipRepository.classify(item.clip).kind == ClipKind.CODE
                            val trailing = when (item) {
                                is KeyboardItem.Clip ->
                                    if (tab == SAVED_TAB) "" else ClipRepository.metaFor(item.clip, deviceName)
                                is KeyboardItem.Snippet -> snippetKeywordLabel(item.snippet.keyword).orEmpty()
                                is KeyboardItem.Link -> snippetKeywordLabel(item.link.keyword).orEmpty()
                            }
                            KeyboardRow(
                                title = item.title,
                                titleMono = isCode,
                                trailing = trailing,
                                trailingMono = item !is KeyboardItem.Clip,
                                flashed = flashedKey == item.key,
                                showDivider = index < items.lastIndex,
                                onClick = {
                                    performYankHaptic(view, YankHaptic.TAP)
                                    val report: (Boolean, String?) -> Unit = { ok, error ->
                                        if (ok) {
                                            flash(item.key)
                                        } else if (error != null) {
                                            showError(error)
                                        }
                                    }
                                    when (item) {
                                        is KeyboardItem.Clip -> onInsertClip(item.clip, report)
                                        is KeyboardItem.Snippet -> onInsertSaved(SnippetTemplate(item.snippet.text), report)
                                        is KeyboardItem.Link ->
                                            onInsertSaved(SnippetTemplate(item.link.address, encodeQuery = true), report)
                                    }
                                },
                            )
                        }
                    }
                }
                val errorText = statusError
                if (errorText != null) {
                    Surface(
                        shape = RoundedCornerShape(YankRadius.inset),
                        color = MaterialTheme.colorScheme.inverseSurface,
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .padding(YankSpace.s2)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                    ) {
                        Text(
                            text = errorText,
                            fontSize = YankType.meta,
                            fontWeight = FontWeight.Bold,
                            color = MaterialTheme.colorScheme.inverseOnSurface,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(horizontal = YankSpace.s3, vertical = YankSpace.s2),
                        )
                    }
                }
            }
        }

        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(KEYBOARD_EDGE),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(KEY_GAP),
        ) {
            KeyCapButton(
                icon = Icons.Outlined.Language,
                contentDescription = "Switch keyboard",
                onClick = {
                    performYankHaptic(view, YankHaptic.TAP)
                    onSwitchKeyboard()
                },
            )
            KeyCapButton(
                icon = Icons.Outlined.Abc,
                minWidth = TYPING_KEY_WIDTH,
                contentDescription = "Typing keys",
                onClick = {
                    performYankHaptic(view, YankHaptic.TAP)
                    onShowTyping()
                },
            )
            Spacer(modifier = Modifier.weight(1f))
            KeyCapButton(
                icon = Icons.AutoMirrored.Outlined.Backspace,
                contentDescription = "Delete",
                repeatOnHold = true,
                onClick = onDelete,
            )
            KeyCapButton(
                icon = Icons.AutoMirrored.Outlined.KeyboardReturn,
                minWidth = RETURN_KEY_WIDTH,
                contentDescription = "Enter",
                onClick = {
                    performYankHaptic(view, YankHaptic.TAP)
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
            .padding(horizontal = YankSpace.s4),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = message,
            fontSize = YankType.meta,
            color = LocalYankColors.current.text2,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun KeyboardRow(
    title: String,
    titleMono: Boolean,
    trailing: String,
    trailingMono: Boolean,
    flashed: Boolean,
    showDivider: Boolean,
    onClick: () -> Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    val colors = LocalYankColors.current
    val background by animateColorAsState(
        targetValue = if (flashed) colors.tint else Color.Transparent,
        animationSpec = if (reduceMotion) snap() else tween(durationMillis = YankMotion.QUICK_MS),
        label = "rowFlash",
    )
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .height(YankControlTarget.keyboardRow)
            .background(background)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .padding(horizontal = YankSpace.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.s3),
        ) {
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

@Composable
private fun KeyCapButton(
    icon: ImageVector,
    contentDescription: String,
    minWidth: Dp = KEY_MIN_WIDTH,
    repeatOnHold: Boolean = false,
    onClick: () -> Unit,
) {
    val view = LocalView.current
    val reduceMotion = LocalReduceMotion.current
    val scope = rememberCoroutineScope()
    var pressed by remember { mutableStateOf(false) }

    val interactionModifier = if (repeatOnHold) {
        Modifier
            .pointerInput(onClick) {
                awaitPointerEventScope {
                    while (true) {
                        awaitFirstDown(requireUnconsumed = false)
                        pressed = true
                        performYankHaptic(view, YankHaptic.TAP)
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

    YankKeyCap(
        modifier = Modifier
            .graphicsLayer { alpha = if (pressed && !reduceMotion) PRESSED_KEY_ALPHA else 1f }
            .then(interactionModifier),
    ) {
        Box(
            modifier = Modifier
                .height(YankControlTarget.keyboardRow)
                .widthIn(min = minWidth),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = if (repeatOnHold) null else contentDescription,
                modifier = Modifier.size(KEY_ICON),
            )
        }
    }
}

private const val PRESSED_KEY_ALPHA = 0.6f
