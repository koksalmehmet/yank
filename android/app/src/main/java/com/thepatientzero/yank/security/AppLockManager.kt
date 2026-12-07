// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.security

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.SystemClock
import android.util.Log
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import com.thepatientzero.yank.data.AppLockTimeout
import com.thepatientzero.yank.data.SettingsStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

enum class AppLockAvailability {
    AVAILABLE,
    NONE_ENROLLED,
    HARDWARE_UNAVAILABLE,
    UNAVAILABLE,
}

class AppLockManager(
    context: Context,
    private val settingsStore: SettingsStore,
    private val scope: CoroutineScope,
) {
    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val keyguardManager = appContext.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager

    private val _isLocked = MutableStateFlow(computeInitialLocked())
    val isLocked: StateFlow<Boolean> = _isLocked.asStateFlow()

    private val _unlockSequence = MutableStateFlow(0)
    val unlockSequence: StateFlow<Int> = _unlockSequence.asStateFlow()

    private var idleJob: Job? = null
    private var authenticating = false
    private var lockGeneration = 0L
    private var activeAuthGeneration = NO_GENERATION
    private var activePrompt: BiometricPrompt? = null
    // Keyboard paste is authorised on its own. It does not keep the rest of Yank unlocked.
    private val _keyboardPasteAuthorized = MutableStateFlow(false)
    val keyboardPasteAuthorized: StateFlow<Boolean> = _keyboardPasteAuthorized.asStateFlow()
    private var keyboardGrantAttached = false
    private var grantedPackage: String? = null
    private var grantedFieldId = 0
    private var grantedInputType = 0
    private var grantedImeOptions = 0

    private val screenOffReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                lockNow()
            }
        }
    }

    init {
        val filter = IntentFilter(Intent.ACTION_SCREEN_OFF)
        ContextCompat.registerReceiver(
            appContext,
            screenOffReceiver,
            filter,
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        if (!_isLocked.value && settingsStore.settings.value.appLockEnabled) {
            scheduleIdleRelock()
        }
    }

    fun currentLockGeneration(): Long = lockGeneration

    // Cold starts always begin locked so a missed screen lock while the process was dead
    // cannot carry an earlier unlock timestamp forward.
    private fun computeInitialLocked(): Boolean {
        clearUnlockTimestamp()
        return settingsStore.settings.value.appLockEnabled
    }

    private fun isDeviceLocked(): Boolean = keyguardManager?.isDeviceLocked == true

    private fun isExpired(timeout: AppLockTimeout): Boolean {
        if (isDeviceLocked()) return true
        val unlockedElapsed = prefs.getLong(KEY_UNLOCKED_ELAPSED_MS, NO_TIMESTAMP)
        if (unlockedElapsed == NO_TIMESTAMP) return true
        val nowElapsed = SystemClock.elapsedRealtime()
        if (nowElapsed < unlockedElapsed) return true
        // Immediately has no idle timer. A fresh unlock stays valid until background or screen-off.
        if (timeout.seconds <= 0) return false
        return (nowElapsed - unlockedElapsed) >= timeout.seconds * MILLIS_PER_SECOND
    }

    fun applySettings(enabled: Boolean, timeout: AppLockTimeout): Boolean {
        val wasEnabled = settingsStore.settings.value.appLockEnabled
        if (wasEnabled) {
            refreshLockState()
            if (_isLocked.value && !enabled) {
                return false
            }
        }
        settingsStore.setAppLockEnabled(enabled)
        settingsStore.setAppLockTimeout(timeout)

        if (!enabled) {
            revokeKeyboardPaste()
            cancelPendingAuthentication()
            lockGeneration += 1
            idleJob?.cancel()
            idleJob = null
            clearUnlockTimestamp()
            _isLocked.value = false
            return true
        }

        if (!wasEnabled) {
            markUnlockedNow()
            return true
        }

        if (!_isLocked.value) {
            refreshLockState()
            if (!_isLocked.value) {
                scheduleIdleRelock()
            }
        }
        return true
    }

    fun setTimeout(timeout: AppLockTimeout): Boolean {
        if (settingsStore.settings.value.appLockEnabled) {
            refreshLockState()
            if (_isLocked.value) return false
        }
        settingsStore.setAppLockTimeout(timeout)
        if (settingsStore.settings.value.appLockEnabled && !_isLocked.value) {
            refreshLockState()
            if (!_isLocked.value) {
                scheduleIdleRelock()
            }
        }
        return true
    }

    fun checkAvailability(): Pair<AppLockAvailability, String?> {
        val availability = BiometricManager.from(appContext).canAuthenticate(allowedAuthenticators())
        return when (availability) {
            BiometricManager.BIOMETRIC_SUCCESS -> AppLockAvailability.AVAILABLE to null
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED ->
                AppLockAvailability.NONE_ENROLLED to
                    "Set up a screen lock or biometric in Android Settings before turning on Require screen lock."
            BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE,
            BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE,
            -> AppLockAvailability.HARDWARE_UNAVAILABLE to
                "Screen lock verification is unavailable on this device."
            else -> AppLockAvailability.UNAVAILABLE to "Could not verify screen lock availability."
        }
    }

    fun authenticateToDisable(
        activity: FragmentActivity,
        onResult: (disabled: Boolean, errorMessage: String?) -> Unit,
    ) {
        if (!settingsStore.settings.value.appLockEnabled) {
            onResult(true, null)
            return
        }
        if (!activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) || isDeviceLocked()) {
            onResult(false, "Unlock your phone first.")
            return
        }
        if (authenticating) return

        val (availability, availabilityMessage) = checkAvailability()
        if (availability != AppLockAvailability.AVAILABLE) {
            onResult(false, availabilityMessage)
            return
        }

        val startGeneration = lockGeneration
        authenticating = true
        activeAuthGeneration = startGeneration
        val executor = ContextCompat.getMainExecutor(activity)
        val prompt = BiometricPrompt(
            activity,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    val isCurrent = activeAuthGeneration == startGeneration
                    if (isCurrent) {
                        authenticating = false
                        activeAuthGeneration = NO_GENERATION
                        activePrompt = null
                    }
                    val validSession = isCurrent &&
                        lockGeneration == startGeneration &&
                        activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        !isDeviceLocked()
                    if (!validSession) {
                        onResult(false, null)
                        return
                    }
                    markUnlockedNow()
                    val applied = applySettings(false, settingsStore.settings.value.appLockTimeout)
                    onResult(applied, if (applied) null else "Could not turn off Require screen lock.")
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    val isCurrent = activeAuthGeneration == startGeneration
                    if (isCurrent) {
                        authenticating = false
                        activeAuthGeneration = NO_GENERATION
                        activePrompt = null
                    }
                    if (!isCurrent || lockGeneration != startGeneration) {
                        onResult(false, null)
                        return
                    }
                    val isCancelled = errorCode == BiometricPrompt.ERROR_USER_CANCELED ||
                        errorCode == BiometricPrompt.ERROR_NEGATIVE_BUTTON ||
                        errorCode == BiometricPrompt.ERROR_CANCELED
                    if (isCancelled) {
                        onResult(false, null)
                    } else {
                        Log.w(TAG, "Disable verification error code=$errorCode")
                        onResult(false, "Could not verify your identity.")
                    }
                }

                override fun onAuthenticationFailed() = Unit
            },
        )
        activePrompt = prompt
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("Turn off Require screen lock")
            .setSubtitle("Verify your identity to turn off Require screen lock")
            .setAllowedAuthenticators(allowedAuthenticators())
            .build()
        prompt.authenticate(info)
    }

    fun refreshLockState(): Boolean {
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled) {
            _isLocked.value = false
            return false
        }
        if (isDeviceLocked()) {
            lockNow()
            return true
        }
        if (authenticating) return _isLocked.value
        if (_isLocked.value) {
            return true
        }
        if (settings.appLockTimeout != AppLockTimeout.IMMEDIATELY && isExpired(settings.appLockTimeout)) {
            lockNow()
            return true
        }
        return false
    }

    fun isKeyboardLocked(): Boolean {
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled) return false
        if (_keyboardPasteAuthorized.value) return false
        return _isLocked.value || isExpired(settings.appLockTimeout)
    }

    fun lockKeyboardIfNeeded() {
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled || _isLocked.value) return
        if (isExpired(settings.appLockTimeout)) {
            lockNow()
        }
    }

    fun grantKeyboardPaste() {
        keyboardGrantAttached = false
        grantedPackage = null
        grantedFieldId = 0
        grantedInputType = 0
        grantedImeOptions = 0
        _keyboardPasteAuthorized.value = true
    }

    fun revokeKeyboardPaste() {
        keyboardGrantAttached = false
        _keyboardPasteAuthorized.value = false
    }

    fun onKeyboardShown(packageName: String?, fieldId: Int, inputType: Int, imeOptions: Int) {
        if (!_keyboardPasteAuthorized.value) return
        if (!keyboardGrantAttached) {
            keyboardGrantAttached = true
            grantedPackage = packageName
            grantedFieldId = fieldId
            grantedInputType = inputType
            grantedImeOptions = imeOptions
            return
        }
        if (keyboardEditorChanged(packageName, fieldId, inputType, imeOptions)) {
            revokeKeyboardPaste()
        }
    }

    fun onKeyboardEditorChanged(packageName: String?, fieldId: Int, inputType: Int, imeOptions: Int) {
        if (!_keyboardPasteAuthorized.value || !keyboardGrantAttached) return
        if (keyboardEditorChanged(packageName, fieldId, inputType, imeOptions)) {
            revokeKeyboardPaste()
        }
    }

    fun onKeyboardHidden() {
        if (!keyboardGrantAttached) return
        revokeKeyboardPaste()
    }

    private fun keyboardEditorChanged(
        packageName: String?,
        fieldId: Int,
        inputType: Int,
        imeOptions: Int,
    ): Boolean {
        return packageName != grantedPackage ||
            fieldId != grantedFieldId ||
            inputType != grantedInputType ||
            imeOptions != grantedImeOptions
    }

    fun onAppBackgrounded() {
        if (authenticating) {
            lockGeneration += 1
            cancelPendingAuthentication()
        }
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled) return
        if (settings.appLockTimeout != AppLockTimeout.IMMEDIATELY) return
        // Keep a keyboard paste grant. The grant ends on paste, an editor change, or keyboard close.
        lockSession()
    }

    fun onAppForegrounded() {
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled) return
        refreshLockState()
        if (!_isLocked.value) {
            scheduleIdleRelock()
        }
    }

    fun recordActivity() {
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled || _isLocked.value) return
        prefs.edit().putLong(KEY_UNLOCKED_ELAPSED_MS, SystemClock.elapsedRealtime()).apply()
        scheduleIdleRelock()
    }

    fun lockNow() {
        revokeKeyboardPaste()
        lockSession()
    }

    private fun lockSession() {
        if (!settingsStore.settings.value.appLockEnabled) return
        lockGeneration += 1
        cancelPendingAuthentication()
        idleJob?.cancel()
        idleJob = null
        clearUnlockTimestamp()
        _isLocked.value = true
    }

    fun promptUnlock(
        activity: FragmentActivity,
        subtitle: String = "Verify your identity to continue",
        onResult: (unlocked: Boolean, errorMessage: String?) -> Unit,
    ) {
        if (!settingsStore.settings.value.appLockEnabled) {
            _isLocked.value = false
            onResult(true, null)
            return
        }
        if (!activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) return
        if (isDeviceLocked()) return
        if (authenticating) return

        val authenticators = allowedAuthenticators()
        val availability = BiometricManager.from(activity).canAuthenticate(authenticators)
        if (availability != BiometricManager.BIOMETRIC_SUCCESS) {
            val message = when (availability) {
                BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED ->
                    "Set up a screen lock or biometric in Android Settings to unlock Yank."
                BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE,
                BiometricManager.BIOMETRIC_ERROR_HW_UNAVAILABLE,
                -> "Biometric or device credential verification is unavailable."
                else -> "Could not start verification."
            }
            onResult(false, message)
            return
        }

        val startGeneration = lockGeneration
        authenticating = true
        activeAuthGeneration = startGeneration
        val executor = ContextCompat.getMainExecutor(activity)
        val prompt = BiometricPrompt(
            activity,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    val isCurrent = activeAuthGeneration == startGeneration
                    if (isCurrent) {
                        authenticating = false
                        activeAuthGeneration = NO_GENERATION
                        activePrompt = null
                    }
                    val validSession = isCurrent &&
                        lockGeneration == startGeneration &&
                        settingsStore.settings.value.appLockEnabled &&
                        activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        !isDeviceLocked()
                    if (!validSession) {
                        onResult(false, null)
                        return
                    }
                    markUnlockedNow()
                    onResult(true, null)
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    val isCurrent = activeAuthGeneration == startGeneration
                    if (isCurrent) {
                        authenticating = false
                        activeAuthGeneration = NO_GENERATION
                        activePrompt = null
                    }
                    if (!isCurrent || lockGeneration != startGeneration) {
                        onResult(false, null)
                        return
                    }
                    val isCancelled = errorCode == BiometricPrompt.ERROR_USER_CANCELED ||
                        errorCode == BiometricPrompt.ERROR_NEGATIVE_BUTTON ||
                        errorCode == BiometricPrompt.ERROR_CANCELED
                    if (isCancelled) {
                        onResult(false, null)
                    } else {
                        Log.w(TAG, "Biometric verification error code=$errorCode")
                        onResult(false, "Could not verify your identity.")
                    }
                }

                override fun onAuthenticationFailed() {
                    // System prompt stays open and lets the user retry or fall back to device credential.
                }
            },
        )
        activePrompt = prompt

        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("Unlock Yank")
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(authenticators)
            .build()

        prompt.authenticate(info)
    }

    private fun cancelPendingAuthentication() {
        val prompt = activePrompt
        activePrompt = null
        activeAuthGeneration = NO_GENERATION
        authenticating = false
        prompt?.cancelAuthentication()
    }

    private fun markUnlockedNow() {
        prefs.edit().putLong(KEY_UNLOCKED_ELAPSED_MS, SystemClock.elapsedRealtime()).apply()
        _isLocked.value = false
        _unlockSequence.value += 1
        scheduleIdleRelock()
    }

    private fun clearUnlockTimestamp() {
        prefs.edit().remove(KEY_UNLOCKED_ELAPSED_MS).apply()
    }

    private fun scheduleIdleRelock() {
        idleJob?.cancel()
        idleJob = null
        val settings = settingsStore.settings.value
        if (!settings.appLockEnabled || _isLocked.value || settings.appLockTimeout == AppLockTimeout.IMMEDIATELY) {
            return
        }
        val unlockedElapsed = prefs.getLong(KEY_UNLOCKED_ELAPSED_MS, SystemClock.elapsedRealtime())
        val deadline = unlockedElapsed + settings.appLockTimeout.seconds * MILLIS_PER_SECOND
        val delayMs = (deadline - SystemClock.elapsedRealtime()).coerceAtLeast(0L)
        idleJob = scope.launch(Dispatchers.Main) {
            delay(delayMs)
            refreshLockState()
        }
    }

    private fun allowedAuthenticators(): Int {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            BiometricManager.Authenticators.BIOMETRIC_STRONG or
                BiometricManager.Authenticators.DEVICE_CREDENTIAL
        } else {
            BiometricManager.Authenticators.BIOMETRIC_WEAK or
                BiometricManager.Authenticators.DEVICE_CREDENTIAL
        }
    }

    companion object {
        private const val TAG = "YankAppLock"
        private const val PREFS_NAME = "yank_app_lock_state"
        private const val KEY_UNLOCKED_ELAPSED_MS = "unlocked_elapsed_ms"
        private const val NO_TIMESTAMP = -1L
        private const val NO_GENERATION = -1L
        private const val MILLIS_PER_SECOND = 1000L
    }
}
