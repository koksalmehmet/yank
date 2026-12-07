// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.onboarding

import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.provider.Settings
import android.util.Log
import android.view.inputmethod.InputMethodManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.thepatientzero.yank.R
import com.thepatientzero.yank.capture.SaveClipboardTileService
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.delay

enum class TileAddOutcome {
    ADDED,
    ALREADY_ADDED,
    NOT_ADDED,
    MANUAL_HINT,
}

private val TITLE_TOP = 56.dp
private val TITLE_LINE = 36.sp
private val FIELD_TOP = YankSpace.s6
private val ACTIONS_BOTTOM = 40.dp
private val ACTION_HEIGHT = 48.dp

@Composable
fun FirstRunScreen(onContinue: () -> Unit) {
    val context = LocalContext.current
    val view = LocalView.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val windowInfo = LocalWindowInfo.current
    val colors = LocalYankColors.current

    var keyboardEnabled by remember { mutableStateOf(isYankKeyboardEnabled(context)) }
    var keyboardSelected by remember { mutableStateOf(isYankKeyboardSelected(context)) }
    var awaitingPickerAfterEnable by rememberSaveable { mutableStateOf(false) }
    var triggerPickerNonce by remember { mutableIntStateOf(0) }
    var tryText by rememberSaveable { mutableStateOf("") }

    fun refreshKeyboardStatus() {
        val nowEnabled = isYankKeyboardEnabled(context)
        val nowSelected = nowEnabled && isYankKeyboardSelected(context)
        if ((nowEnabled && !keyboardEnabled) || (nowSelected && !keyboardSelected)) {
            performYankHaptic(view, YankHaptic.CONFIRM)
        }
        keyboardEnabled = nowEnabled
        keyboardSelected = nowSelected
        if (awaitingPickerAfterEnable && nowEnabled) {
            awaitingPickerAfterEnable = false
            if (!nowSelected) {
                triggerPickerNonce += 1
            }
        }
    }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                refreshKeyboardStatus()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    LaunchedEffect(windowInfo.isWindowFocused) {
        if (windowInfo.isWindowFocused) {
            refreshKeyboardStatus()
        }
    }

    LaunchedEffect(triggerPickerNonce) {
        if (triggerPickerNonce > 0) {
            delay(PICKER_RETURN_DELAY_MS)
            showSystemKeyboardPicker(context)
        }
    }

    val ready = keyboardEnabled && keyboardSelected

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = MaterialTheme.colorScheme.surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .navigationBarsPadding()
                .imePadding(),
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .padding(start = YankSpace.s5, end = YankSpace.s5, top = TITLE_TOP),
            ) {
                Text(
                    text = "Paste from Yank in any app",
                    fontSize = YankType.display,
                    lineHeight = TITLE_LINE,
                )
                Spacer(modifier = Modifier.height(FIELD_TOP))
                TextField(
                    value = tryText,
                    onValueChange = { tryText = it },
                    placeholder = { Text("Try the Yank keyboard here", color = colors.text2) },
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = colors.field,
                        unfocusedContainerColor = colors.field,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                )
            }

            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = YankSpace.s5, end = YankSpace.s5, bottom = ACTIONS_BOTTOM),
                verticalArrangement = Arrangement.spacedBy(YankSpace.s2),
            ) {
                Button(
                    onClick = {
                        performYankHaptic(view, YankHaptic.TAP)
                        when {
                            ready -> onContinue()
                            keyboardEnabled -> showSystemKeyboardPicker(context)
                            else -> {
                                awaitingPickerAfterEnable = true
                                context.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
                            }
                        }
                    },
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(ACTION_HEIGHT),
                ) {
                    Text(
                        text = when {
                            ready -> "Done"
                            keyboardEnabled -> "Choose the Yank keyboard"
                            else -> "Turn on the Yank keyboard"
                        },
                    )
                }
                if (!ready) {
                    TextButton(
                        onClick = onContinue,
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.onSurface),
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(ACTION_HEIGHT),
                    ) {
                        Text("Later")
                    }
                }
            }
        }
    }
}

fun isYankKeyboardEnabled(context: Context): Boolean {
    val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager ?: return false
    return imm.enabledInputMethodList.any { it.packageName == context.packageName }
}

fun isYankKeyboardSelected(context: Context): Boolean {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager ?: return false
        return imm.currentInputMethodInfo?.packageName == context.packageName
    }
    val current = try {
        Settings.Secure.getString(context.contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD).orEmpty()
    } catch (error: Exception) {
        Log.w(FIRST_RUN_TAG, "Unable to inspect selected input method: ${error.message}")
        ""
    }
    return current.startsWith("${context.packageName}/")
}

fun showSystemKeyboardPicker(context: Context) {
    val imm = context.getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
    imm?.showInputMethodPicker()
}

fun requestAddSaveClipboardTile(context: Context, onResult: (TileAddOutcome) -> Unit) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        val statusBar = context.getSystemService(StatusBarManager::class.java)
        if (statusBar != null) {
            statusBar.requestAddTileService(
                ComponentName(context, SaveClipboardTileService::class.java),
                context.getString(R.string.tile_save_clipboard),
                Icon.createWithResource(context, R.drawable.ic_tile_yank),
                context.mainExecutor,
            ) { resultCode ->
                val outcome = when (resultCode) {
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED -> TileAddOutcome.ADDED
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED -> TileAddOutcome.ALREADY_ADDED
                    else -> TileAddOutcome.NOT_ADDED
                }
                onResult(outcome)
            }
            return
        }
    }
    onResult(TileAddOutcome.MANUAL_HINT)
}

private const val FIRST_RUN_TAG = "YankFirstRun"
private const val PICKER_RETURN_DELAY_MS = 200L
