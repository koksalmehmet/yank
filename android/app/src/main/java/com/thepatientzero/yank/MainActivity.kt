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
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.lifecycleScope
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.rememberNavController
import com.thepatientzero.yank.capture.CaptureResult
import com.thepatientzero.yank.capture.ClipboardCapture
import com.thepatientzero.yank.ui.history.HistoryScreen
import com.thepatientzero.yank.ui.onboarding.FirstRunScreen
import com.thepatientzero.yank.ui.settings.SettingsScreen
import com.thepatientzero.yank.ui.sync.SyncScreen
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTheme
import com.thepatientzero.yank.ui.theme.YankTypeScale
import kotlinx.coroutines.launch

class MainActivity : FragmentActivity() {
    private val app: YankApplication get() = requireNotNull(application as? YankApplication)
    private var unlockPromptRequest by mutableIntStateOf(0)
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
            val clips by app.clipRepository.observeLiveClips().collectAsState(initial = null)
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

            YankTheme(
                accent = settings.accent,
                useDynamicColor = settings.useDynamicColor,
                hapticsEnabled = settings.hapticsEnabled,
            ) {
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
                    AppLockOverlay(
                        errorMessage = lockErrorMessage,
                        onUnlock = {
                            pendingKeyboardPasteUnlock = false
                            triggerBiometricUnlock()
                        },
                    )
                } else {
                    val navController = rememberNavController()
                    val startDestination = if (settings.firstRunCompleted) ROUTE_HISTORY else ROUTE_FIRST_RUN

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

                    Box(modifier = Modifier.fillMaxSize()) {
                        Box(modifier = contentModifier) {
                            NavHost(
                                navController = navController,
                                startDestination = startDestination,
                            ) {
                                composable(ROUTE_FIRST_RUN) {
                                    FirstRunScreen(
                                        syncConnected = syncState.connected,
                                        tileAdded = settings.tileAdded,
                                        onTileAdded = { app.settingsStore.setTileAdded(true) },
                                        onOpenSync = { navController.navigate(ROUTE_SYNC) },
                                        onContinue = {
                                            app.settingsStore.setFirstRunCompleted(true)
                                            navController.navigate(ROUTE_HISTORY) {
                                                popUpTo(ROUTE_FIRST_RUN) { inclusive = true }
                                            }
                                        },
                                    )
                                }

                                composable(ROUTE_HISTORY) {
                                    HistoryScreen(
                                        clips = clips,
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
                                        onOpenSync = { navController.navigate(ROUTE_SYNC) },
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
                                        onBack = { navController.popBackStack() },
                                        onOpenSync = { navController.navigate(ROUTE_SYNC) },
                                    )
                                }

                                composable(ROUTE_SYNC) {
                                    SyncScreen(
                                        syncState = syncState,
                                        syncEngine = app.syncEngine,
                                        repository = app.clipRepository,
                                        onBack = { navController.popBackStack() },
                                    )
                                }
                            }
                        }

                        if (!isActivityResumed && settings.appLockEnabled) {
                            Box(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .background(MaterialTheme.colorScheme.surface),
                            )
                        }
                    }
                }
            }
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
            if (currentSettings.captureOnOpen && !currentSettings.capturePaused) {
                when (
                    val result = ClipboardCapture.captureCurrentClipboard(
                        context = this@MainActivity,
                        repository = app.clipRepository,
                        retention = currentSettings.retention,
                        historyLimit = currentSettings.historyLimit,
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
            app.clipRepository.pruneHistory(currentSettings.retention, currentSettings.historyLimit)
            if (app.syncEngine.isConnected()) {
                app.syncEngine.syncNow()
            }
        }
    }

    private fun handleUnlockIntent(intent: Intent?) {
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
        private const val TAG = "YankMainActivity"
        const val EXTRA_UNLOCK_REQUEST = "com.thepatientzero.yank.UNLOCK_REQUEST"
        private const val ROUTE_FIRST_RUN = "first_run"
        private const val ROUTE_HISTORY = "history"
        private const val ROUTE_SETTINGS = "settings"
        private const val ROUTE_SYNC = "sync"
        private const val UNLOCK_BLUR_DP = 10f
        private const val UNLOCK_INITIAL_ALPHA = 0.72f
    }
}

@Composable
private fun AppLockOverlay(
    errorMessage: String?,
    onUnlock: () -> Unit,
) {
    val yankColors = LocalYankColors.current
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.surface)
            .padding(horizontal = YankSpace.xxxl),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(
            imageVector = Icons.Outlined.Lock,
            contentDescription = null,
            tint = yankColors.secondaryInk,
            modifier = Modifier.size(36.dp),
        )
        Spacer(modifier = Modifier.height(YankSpace.xl))
        Text(
            text = "Yank is locked",
            fontSize = YankTypeScale.stat,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onSurface,
        )
        if (errorMessage != null) {
            Spacer(modifier = Modifier.height(YankSpace.md))
            Text(
                text = errorMessage,
                fontSize = YankTypeScale.body,
                color = yankColors.danger,
                textAlign = TextAlign.Center,
            )
        }
        Spacer(modifier = Modifier.height(YankSpace.xxxl))
        Button(
            onClick = onUnlock,
            shape = RoundedCornerShape(YankRadius.md),
            colors = ButtonDefaults.buttonColors(
                containerColor = yankColors.accentFill,
                contentColor = yankColors.onAccentFill,
            ),
            modifier = Modifier.heightIn(min = YankControlTarget.touch),
        ) {
            Text(text = "Unlock", fontWeight = FontWeight.SemiBold)
        }
    }
}
