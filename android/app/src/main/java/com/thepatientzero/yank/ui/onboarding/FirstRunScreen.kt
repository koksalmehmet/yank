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
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.graphics.drawable.toBitmap
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.thepatientzero.yank.R
import com.thepatientzero.yank.capture.SaveClipboardTileService
import com.thepatientzero.yank.ui.components.DrawnTick
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.delay

enum class TileAddOutcome {
    ADDED,
    ALREADY_ADDED,
    NOT_ADDED,
    MANUAL_HINT,
}

@Composable
fun FirstRunScreen(
    syncConnected: Boolean,
    tileAdded: Boolean,
    onTileAdded: () -> Unit,
    onOpenSync: () -> Unit,
    onContinue: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val windowInfo = LocalWindowInfo.current
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current
    val reduceMotion = LocalReduceMotion.current

    var keyboardEnabled by remember { mutableStateOf(isYankKeyboardEnabled(context)) }
    var keyboardSelected by remember { mutableStateOf(isYankKeyboardSelected(context)) }
    var awaitingPickerAfterEnable by rememberSaveable { mutableStateOf(false) }
    var triggerPickerNonce by remember { mutableStateOf(0) }
    var showMoreWays by rememberSaveable { mutableStateOf(false) }
    var tileHintMessage by remember { mutableStateOf<String?>(null) }

    fun refreshKeyboardStatus() {
        val nowEnabled = isYankKeyboardEnabled(context)
        val nowSelected = nowEnabled && isYankKeyboardSelected(context)
        if ((nowEnabled && !keyboardEnabled) || (nowSelected && !keyboardSelected)) {
            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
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

    val appIconBitmap = remember(context) {
        context.packageManager.getApplicationIcon(context.applicationInfo)
            .toBitmap(APP_ICON_BITMAP_PX, APP_ICON_BITMAP_PX)
            .asImageBitmap()
    }

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = MaterialTheme.colorScheme.surface,
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .navigationBarsPadding()
                .padding(horizontal = YankSpace.xxxl, vertical = YankSpace.xxxl),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Spacer(modifier = Modifier.height(40.dp))

                Image(
                    bitmap = appIconBitmap,
                    contentDescription = "Yank",
                    modifier = Modifier
                        .size(72.dp)
                        .clip(RoundedCornerShape(YankRadius.window)),
                )

                Spacer(modifier = Modifier.height(YankSpace.xl))

                YankWordmark(fontSize = YankTypeScale.display)

                Spacer(modifier = Modifier.height(40.dp))

                SetupOptionRow(
                    title = "Turn on the Yank keyboard",
                    supporting = if (keyboardEnabled && !keyboardSelected) {
                        "Enabled · choose Yank Keyboard"
                    } else {
                        null
                    },
                    actionLabel = if (keyboardEnabled) "Choose" else "Turn on",
                    done = keyboardEnabled && keyboardSelected,
                    onClick = {
                        if (!keyboardEnabled) {
                            awaitingPickerAfterEnable = true
                            context.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
                        } else {
                            showSystemKeyboardPicker(context)
                        }
                    },
                )

                HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline)

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = YankControlTarget.touch)
                        .clickable {
                            showMoreWays = !showMoreWays
                            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                        }
                        .semantics { role = Role.Button }
                        .padding(vertical = YankSpace.md),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = "More ways to save",
                        fontSize = YankTypeScale.input,
                        fontWeight = FontWeight.SemiBold,
                        color = yankColors.secondaryInk,
                    )
                    Icon(
                        imageVector = if (showMoreWays) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore,
                        contentDescription = if (showMoreWays) "Collapse" else "Expand",
                        tint = yankColors.secondaryInk,
                    )
                }

                val expandEnter = if (reduceMotion) {
                    EnterTransition.None
                } else {
                    fadeIn(tween(YankMotion.STATE_MS)) + expandVertically(tween(YankMotion.STATE_MS))
                }
                val expandExit = if (reduceMotion) {
                    ExitTransition.None
                } else {
                    fadeOut(tween(YankMotion.QUICK_MS)) + shrinkVertically(tween(YankMotion.QUICK_MS))
                }

                AnimatedVisibility(
                    visible = showMoreWays,
                    enter = expandEnter,
                    exit = expandExit,
                ) {
                    Column(modifier = Modifier.fillMaxWidth()) {
                        SetupOptionRow(
                            title = "Add the Quick Settings tile",
                            supporting = tileHintMessage,
                            actionLabel = "Add",
                            done = tileAdded,
                            onClick = {
                                tileHintMessage = null
                                requestAddSaveClipboardTile(context) { outcome ->
                                    when (outcome) {
                                        TileAddOutcome.ADDED,
                                        TileAddOutcome.ALREADY_ADDED,
                                        -> {
                                            onTileAdded()
                                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                        }
                                        TileAddOutcome.NOT_ADDED -> Unit
                                        TileAddOutcome.MANUAL_HINT -> {
                                            tileHintMessage = "Edit Quick Settings and drag Save clipboard into your tiles."
                                        }
                                    }
                                }
                            },
                        )
                        HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline)

                        SetupOptionRow(
                            title = "Set up sync",
                            actionLabel = "Set up",
                            done = syncConnected,
                            onClick = onOpenSync,
                        )
                    }
                }
            }

            Spacer(modifier = Modifier.height(YankSpace.lg))

            Button(
                onClick = {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                    onContinue()
                },
                shape = RoundedCornerShape(YankRadius.md),
                colors = ButtonDefaults.buttonColors(
                    containerColor = yankColors.accentFill,
                    contentColor = yankColors.onAccentFill,
                ),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 52.dp),
            ) {
                Text(
                    text = "Start",
                    fontSize = YankTypeScale.title,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
    }
}

@Composable
private fun SetupOptionRow(
    title: String,
    actionLabel: String,
    done: Boolean,
    onClick: () -> Unit,
    supporting: String? = null,
) {
    val yankColors = LocalYankColors.current
    val rowSemantics = if (done) {
        Modifier.semantics(mergeDescendants = true) {
            stateDescription = "Done"
        }
    } else {
        Modifier
    }

    Row(
        modifier = rowSemantics
            .fillMaxWidth()
            .heightIn(min = 64.dp)
            .padding(vertical = YankSpace.md),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(
            modifier = Modifier
                .weight(1f)
                .padding(end = YankSpace.lg),
            verticalArrangement = Arrangement.spacedBy(YankSpace.xxs),
        ) {
            Text(
                text = title,
                fontSize = YankTypeScale.title,
                color = MaterialTheme.colorScheme.onSurface,
            )
            if (supporting != null) {
                Text(
                    text = supporting,
                    fontSize = YankTypeScale.body,
                    color = yankColors.secondaryInk,
                )
            }
        }
        if (done) {
            DrawnTick(
                color = yankColors.success,
                size = 22.dp,
                strokeWidth = 2.4.dp,
                animationKey = 1,
                modifier = Modifier.semantics { contentDescription = "Done" },
            )
        } else {
            OutlinedButton(
                onClick = onClick,
                shape = RoundedCornerShape(YankRadius.md),
                modifier = Modifier
                    .widthIn(min = 96.dp)
                    .heightIn(min = YankControlTarget.touch),
            ) {
                Text(actionLabel)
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
private const val APP_ICON_BITMAP_PX = 192
