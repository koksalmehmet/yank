// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.WindowManager
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.lifecycleScope
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import com.thepatientzero.yank.capture.CaptureResult
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.digest.DigestCard
import com.thepatientzero.yank.ui.clips.ClipsScreen
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.devices.AddDeviceScreen
import com.thepatientzero.yank.ui.devices.ConnectServerScreen
import com.thepatientzero.yank.ui.devices.DevicesScreen
import com.thepatientzero.yank.ui.devices.RecoveryKeyGate
import com.thepatientzero.yank.ui.devices.RecoveryKeyScreen
import com.thepatientzero.yank.ui.digest.DigestScreen
import com.thepatientzero.yank.ui.meetings.MeetingsScreen
import com.thepatientzero.yank.ui.onboarding.FirstRunScreen
import com.thepatientzero.yank.ui.saved.AskLibraryScreen
import com.thepatientzero.yank.ui.saved.AskScope
import com.thepatientzero.yank.ui.saved.NEW_NOTE_ID
import com.thepatientzero.yank.ui.saved.VoiceRecordScreen
import com.thepatientzero.yank.ui.saved.SavedItemScreen
import com.thepatientzero.yank.ui.settings.SettingsScreen
import com.thepatientzero.yank.ui.speech.SpeechScreen
import com.thepatientzero.yank.ui.speech.TypeOnScreen
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankType
import java.time.LocalDate
import java.time.LocalTime
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

class MainActivity : FragmentActivity() {
    private val app: YankApplication get() = requireNotNull(application as? YankApplication)
    private var unlockPromptRequest by mutableIntStateOf(0)
    private var dictationRequested by mutableStateOf(false)
    private var digestRequested by mutableStateOf(false)
    private var isActivityResumed by mutableStateOf(false)
    private var lockErrorMessage by mutableStateOf<String?>(null)
    private var captureErrorMessage by mutableStateOf<String?>(null)
    private var promptedForCurrentLock = false
    private var pendingKeyboardPasteUnlock = false

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        applyWindowPrivacy(app.settingsStore.settings.value.appLockEnabled)
        handleUnlockIntent(intent)

        setContent {
            val settings by app.settingsStore.settings.collectAsState()
            val aiConfig by app.aiProvider.config.collectAsState()
            val clips by app.clipRepository.observeLiveClips().collectAsState(initial = null)
            val snippets by app.clipRepository.observeLiveSnippets().collectAsState(initial = emptyList())
            val quicklinks by app.clipRepository.observeLiveQuicklinks().collectAsState(initial = emptyList())
            val savedItems by app.clipRepository.saved.observeLive().collectAsState(initial = emptyList())
            val digestClosedDay by app.digestDismissal.closedDay.collectAsState()
            var minuteTick by remember { mutableIntStateOf(0) }
            LaunchedEffect(Unit) {
                while (true) {
                    delay(MINUTE_MS)
                    minuteTick += 1
                }
            }
            val digestCard by produceState<DigestCard?>(null, settings.digest, savedItems, digestClosedDay, minuteTick) {
                val now = LocalTime.now()
                val due = settings.digest.enabled && now.hour * MINUTES_PER_HOUR + now.minute >= settings.digest.minutes
                val closedToday = digestClosedDay == LocalDate.now().toString()
                value = if (due && !closedToday) app.digest.build(System.currentTimeMillis()).takeUnless { it.isEmpty } else null
            }
            val syncState by app.syncEngine.state.collectAsState()
            val isLocked by app.appLockManager.isLocked.collectAsState()
            val unlockSequence by app.appLockManager.unlockSequence.collectAsState()

            LaunchedEffect(settings.appLockEnabled) {
                applyWindowPrivacy(settings.appLockEnabled)
            }

            LaunchedEffect(isLocked, isActivityResumed, unlockPromptRequest) {
                if (!isLocked) {
                    if (pendingKeyboardPasteUnlock) {
                        completeKeyboardPasteUnlock()
                    }
                    promptedForCurrentLock = false
                    lockErrorMessage = null
                } else if (isActivityResumed && (!promptedForCurrentLock || unlockPromptRequest > 0)) {
                    promptedForCurrentLock = true
                    triggerBiometricUnlock()
                }
            }

            val darkTheme = isSystemInDarkTheme()
            YankTheme(darkTheme = darkTheme) {
                val reduceMotion = LocalReduceMotion.current
                val revealBlur = remember { Animatable(0f) }
                val revealAlpha = remember { Animatable(1f) }
                var lastAnimatedSequence by remember { mutableIntStateOf(unlockSequence) }

                LaunchedEffect(unlockSequence) {
                    if (unlockSequence != lastAnimatedSequence) {
                        lastAnimatedSequence = unlockSequence
                        if (reduceMotion) {
                            revealBlur.snapTo(0f)
                            revealAlpha.snapTo(1f)
                        } else {
                            revealBlur.snapTo(UNLOCK_BLUR_DP)
                            revealAlpha.snapTo(UNLOCK_INITIAL_ALPHA)
                            launch {
                                revealBlur.animateTo(
                                    0f,
                                    tween(YankMotion.NAVIGATION_MS, easing = FastOutSlowInEasing),
                                )
                            }
                            revealAlpha.animateTo(
                                1f,
                                tween(YankMotion.NAVIGATION_MS, easing = FastOutSlowInEasing),
                            )
                        }
                    }
                }

                if (isLocked) {
                    StatusBarAppearance(darkIcons = !darkTheme)
                    AppLockOverlay(
                        errorMessage = lockErrorMessage,
                        onUnlock = {
                            pendingKeyboardPasteUnlock = false
                            triggerBiometricUnlock()
                        },
                    )
                } else {
                    val navController = rememberNavController()
                    val startDestination = if (settings.firstRunCompleted) ROUTE_CLIPS else ROUTE_FIRST_RUN
                    val currentEntry by navController.currentBackStackEntryAsState()
                    val route = currentEntry?.destination?.route ?: startDestination
                    StatusBarAppearance(darkIcons = !darkTheme && route != ROUTE_CLIPS)
                    // A tap on a notification is answered once: the request is cleared, so a later lock and unlock does not repeat it.
                    LaunchedEffect(digestRequested, settings.firstRunCompleted) {
                        if (digestRequested && settings.firstRunCompleted) {
                            digestRequested = false
                            navController.navigate(ROUTE_DIGEST)
                        }
                    }
                    LaunchedEffect(dictationRequested, settings.firstRunCompleted) {
                        if (dictationRequested && settings.firstRunCompleted) {
                            dictationRequested = false
                            navController.navigate(ROUTE_SPEECH)
                        }
                    }

                    val contentModifier = Modifier
                        .fillMaxSize()
                        .then(
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && revealBlur.value > 0f) {
                                Modifier.blur(revealBlur.value.dp)
                            } else {
                                Modifier
                            },
                        )
                        .graphicsLayer { alpha = revealAlpha.value }

                    Box(modifier = Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
                        Box(modifier = contentModifier) {
                            NavHost(
                                navController = navController,
                                startDestination = startDestination,
                            ) {
                                composable(ROUTE_FIRST_RUN) {
                                    FirstRunScreen(
                                        onContinue = {
                                            app.settingsStore.setFirstRunCompleted(true)
                                            navController.navigate(ROUTE_CLIPS) {
                                                popUpTo(ROUTE_FIRST_RUN) { inclusive = true }
                                            }
                                        },
                                    )
                                }

                                composable(ROUTE_CLIPS) {
                                    ClipsScreen(
                                        clips = clips,
                                        snippets = snippets,
                                        quicklinks = quicklinks,
                                        savedItems = savedItems,
                                        capturePaused = settings.capturePaused,
                                        appLockEnabled = settings.appLockEnabled,
                                        captureError = captureErrorMessage,
                                        onResumeCapture = { app.settingsStore.setCapturePaused(false) },
                                        onDismissCaptureError = { captureErrorMessage = null },
                                        repository = app.clipRepository,
                                        pendingDeleteController = app.pendingDeleteController,
                                        syncEngine = app.syncEngine,
                                        syncState = syncState,
                                        appLockManager = app.appLockManager,
                                        onOpenSettings = { navController.navigate(ROUTE_SETTINGS) },
                                        onOpenSaved = { id -> navController.navigate("$ROUTE_SAVED/$id") },
                                        onNewNote = { navController.navigate("$ROUTE_SAVED/$NEW_NOTE_ID") },
                                        onNewVoice = { navController.navigate(ROUTE_VOICE) },
                                        onAskLibrary = if (aiConfig.isReady) { { navController.navigate("$ROUTE_ASK/${AskScope.LIBRARY.name}") } } else null,
                                        digestCard = digestCard,
                                        onOpenDigest = { navController.navigate(ROUTE_DIGEST) },
                                        onDismissDigest = { app.digestDismissal.dismissToday() },
                                    )
                                }

                                composable("$ROUTE_SAVED/{$ARG_SAVED_ID}") { entry ->
                                    SavedItemScreen(
                                        id = entry.arguments?.getString(ARG_SAVED_ID).orEmpty(),
                                        saved = app.clipRepository.saved,
                                        syncEngine = app.syncEngine,
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable("$ROUTE_ASK/{$ARG_ASK_SCOPE}") { entry ->
                                    AskLibraryScreen(
                                        scope = AskScope.entries.firstOrNull { it.name == entry.arguments?.getString(ARG_ASK_SCOPE) } ?: AskScope.LIBRARY,
                                        saved = app.clipRepository.saved,
                                        provider = app.aiProvider,
                                        onOpenSaved = { id -> navController.navigate("$ROUTE_SAVED/$id") },
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_VOICE) {
                                    VoiceRecordScreen(
                                        onSaved = { id ->
                                            navController.navigate("$ROUTE_SAVED/$id") { popUpTo(ROUTE_VOICE) { inclusive = true } }
                                        },
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_SETTINGS) {
                                    SettingsScreen(
                                        settings = settings,
                                        settingsStore = app.settingsStore,
                                        appLockManager = app.appLockManager,
                                        repository = app.clipRepository,
                                        pendingDeleteController = app.pendingDeleteController,
                                        syncEngine = app.syncEngine,
                                        syncState = syncState,
                                        aiProvider = app.aiProvider,
                                        onBack = { navController.popBackStack() },
                                        onOpenDevices = { navController.navigate(ROUTE_DEVICES) },
                                        onOpenSpeech = { navController.navigate(ROUTE_SPEECH) },
                                        onOpenTypeOn = { navController.navigate(ROUTE_TYPE_ON) },
                                        onOpenMeetings = { navController.navigate(ROUTE_MEETINGS) },
                                        onOpenDigest = { navController.navigate(ROUTE_DIGEST) },
                                        onAddDevice = { navController.navigate(ROUTE_ADD_DEVICE) },
                                    )
                                }

                                composable(ROUTE_DIGEST) {
                                    DigestScreen(
                                        setting = settings.digest,
                                        settingsStore = app.settingsStore,
                                        builder = app.digest,
                                        onOpenSaved = { id -> navController.navigate("$ROUTE_SAVED/$id") },
                                        onDismissBack = { id -> app.clipRepository.saved.dismiss(id) },
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_MEETINGS) {
                                    MeetingsScreen(
                                        recorder = app.meetings,
                                        speech = app.speech,
                                        onOpenSaved = { id -> navController.navigate("$ROUTE_SAVED/$id") },
                                        onOpenDictation = { navController.navigate(ROUTE_SPEECH) },
                                        onAskMeetings = if (aiConfig.isReady) { { navController.navigate("$ROUTE_ASK/${AskScope.MEETINGS.name}") } } else null,
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_TYPE_ON) {
                                    TypeOnScreen(
                                        syncState = syncState,
                                        syncEngine = app.syncEngine,
                                        speech = app.speech,
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_SPEECH) {
                                    SpeechScreen(
                                        settings = settings,
                                        settingsStore = app.settingsStore,
                                        models = app.speech.models,
                                        learned = app.learnedWords,
                                        onBack = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_DEVICES) {
                                    DevicesScreen(
                                        syncState = syncState,
                                        syncEngine = app.syncEngine,
                                        repository = app.clipRepository,
                                        onBack = { navController.popBackStack() },
                                        onAddDevice = { navController.navigate(ROUTE_ADD_DEVICE) },
                                        onUseRecoveryKey = { navController.navigate(ROUTE_RECOVERY_KEY) },
                                        onConnectServer = { navController.navigate(ROUTE_CONNECT_SERVER) },
                                    )
                                }

                                composable(ROUTE_ADD_DEVICE) {
                                    AddDeviceScreen(
                                        syncState = syncState,
                                        syncEngine = app.syncEngine,
                                        repository = app.clipRepository,
                                        onClose = { navController.popBackStack() },
                                    )
                                }

                                composable(ROUTE_RECOVERY_KEY) {
                                    RecoveryKeyScreen(
                                        syncEngine = app.syncEngine,
                                        onClose = { navController.popBackStack() },
                                        onDone = { navController.popBackStack(ROUTE_DEVICES, inclusive = false) },
                                    )
                                }

                                composable(ROUTE_CONNECT_SERVER) {
                                    ConnectServerScreen(
                                        syncEngine = app.syncEngine,
                                        onClose = { navController.popBackStack() },
                                        onDone = { navController.popBackStack(ROUTE_DEVICES, inclusive = false) },
                                    )
                                }
                            }
                        }

                        RecoveryKeyGate(
                            syncState = syncState,
                            syncEngine = app.syncEngine,
                            repository = app.clipRepository,
                        )

                        if (!isActivityResumed && settings.appLockEnabled) {
                            Box(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .background(MaterialTheme.colorScheme.background),
                            )
                        }
                    }
                }
            }
        }
    }

    @Composable
    private fun StatusBarAppearance(darkIcons: Boolean) {
        SideEffect {
            WindowCompat.getInsetsController(window, window.decorView).isAppearanceLightStatusBars = darkIcons
        }
    }

    private fun applyWindowPrivacy(enabled: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            setRecentsScreenshotEnabled(!enabled)
        } else if (enabled) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleUnlockIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        app.appLockManager.onAppForegrounded()
    }

    override fun onResume() {
        super.onResume()
        isActivityResumed = true
    }

    override fun onPause() {
        isActivityResumed = false
        super.onPause()
    }

    override fun onStop() {
        super.onStop()
        promptedForCurrentLock = false
        pendingKeyboardPasteUnlock = false
        app.appLockManager.onAppBackgrounded()
    }

    override fun onUserInteraction() {
        super.onUserInteraction()
        app.appLockManager.recordActivity()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || app.appLockManager.isLocked.value) return
        val currentSettings = app.settingsStore.settings.value
        lifecycleScope.launch {
            if (!currentSettings.capturePaused) {
                when (
                    val result = ClipboardCapture.captureCurrentClipboard(
                        context = this@MainActivity,
                        repository = app.clipRepository,
                        retention = currentSettings.retention,
                        forgetSensitive = currentSettings.forgetSensitive,
                    )
                ) {
                    is CaptureResult.Saved -> {
                        captureErrorMessage = null
                        app.syncEngine.requestBackgroundSync()
                    }
                    is CaptureResult.FailedImageRead -> {
                        Log.w(TAG, "Clipboard image capture failed: ${result.reason}")
                        captureErrorMessage = result.reason
                    }
                    else -> Unit
                }
            }
            app.clipRepository.pruneHistory(currentSettings.retention)
            if (app.syncEngine.isConnected()) {
                app.syncEngine.syncNow()
            }
        }
    }

    private fun handleUnlockIntent(intent: Intent?) {
        if (intent?.getBooleanExtra(EXTRA_OPEN_DIGEST, false) == true) {
            intent.removeExtra(EXTRA_OPEN_DIGEST)
            digestRequested = true
        }
        if (intent?.getBooleanExtra(EXTRA_OPEN_DICTATION, false) == true) {
            intent.removeExtra(EXTRA_OPEN_DICTATION)
            dictationRequested = true
        }
        if (intent?.getBooleanExtra(EXTRA_UNLOCK_REQUEST, false) == true) {
            intent.removeExtra(EXTRA_UNLOCK_REQUEST)
            pendingKeyboardPasteUnlock = true
            unlockPromptRequest += 1
        }
    }

    private fun completeKeyboardPasteUnlock() {
        pendingKeyboardPasteUnlock = false
        app.appLockManager.grantKeyboardPaste()
        if (!moveTaskToBack(true)) {
            finish()
        }
    }

    private fun triggerBiometricUnlock() {
        lockErrorMessage = null
        val forKeyboardPaste = pendingKeyboardPasteUnlock
        app.appLockManager.promptUnlock(
            activity = this,
            subtitle = "Unlock your clipboard history",
        ) { unlocked, error ->
            if (unlocked && forKeyboardPaste) {
                completeKeyboardPasteUnlock()
            } else if (!unlocked) {
                if (forKeyboardPaste) {
                    pendingKeyboardPasteUnlock = false
                }
                if (error != null) {
                    lockErrorMessage = error
                }
            }
        }
    }

    companion object {
        private const val MINUTE_MS = 60_000L
        private const val MINUTES_PER_HOUR = 60
        private const val TAG = "YankMainActivity"
        const val EXTRA_UNLOCK_REQUEST = "com.thepatientzero.yank.UNLOCK_REQUEST"
        const val EXTRA_OPEN_DICTATION = "com.thepatientzero.yank.OPEN_DICTATION"
        const val EXTRA_OPEN_DIGEST = "com.thepatientzero.yank.OPEN_DIGEST"
        private const val ROUTE_FIRST_RUN = "first_run"
        private const val ROUTE_CLIPS = "clips"
        private const val ROUTE_SAVED = "saved"
        private const val ARG_SAVED_ID = "id"
        private const val ROUTE_VOICE = "voice"
        private const val ROUTE_ASK = "ask"
        private const val ARG_ASK_SCOPE = "scope"
        private const val ROUTE_SETTINGS = "settings"
        private const val ROUTE_SPEECH = "speech"
        private const val ROUTE_TYPE_ON = "type_on"
        private const val ROUTE_MEETINGS = "meetings"
        private const val ROUTE_DIGEST = "digest"
        private const val ROUTE_DEVICES = "devices"
        private const val ROUTE_ADD_DEVICE = "add_device"
        private const val ROUTE_RECOVERY_KEY = "recovery_key"
        private const val ROUTE_CONNECT_SERVER = "connect_server"
        private const val UNLOCK_BLUR_DP = 10f
        private const val UNLOCK_INITIAL_ALPHA = 0.72f
    }
}

private val LOCK_ICON_SIZE = 36.dp

@Composable
private fun AppLockOverlay(
    errorMessage: String?,
    onUnlock: () -> Unit,
) {
    val colors = LocalYankColors.current
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.background)
            .padding(horizontal = YankSpace.s5),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(
            imageVector = Icons.Outlined.Lock,
            contentDescription = null,
            tint = colors.text2,
            modifier = Modifier.size(LOCK_ICON_SIZE),
        )
        Spacer(modifier = Modifier.height(YankSpace.s4))
        Text(
            text = "Yank is locked",
            style = MaterialTheme.typography.headlineMedium,
            color = MaterialTheme.colorScheme.onSurface,
        )
        if (errorMessage != null) {
            Spacer(modifier = Modifier.height(YankSpace.s3))
            Text(
                text = errorMessage,
                fontSize = YankType.body,
                color = colors.bad,
                textAlign = TextAlign.Center,
            )
        }
        Spacer(modifier = Modifier.height(YankSpace.s5))
        YankButton(
            onClick = onUnlock,
        ) {
            Text(text = "Unlock", fontWeight = FontWeight.Bold)
        }
    }
}
