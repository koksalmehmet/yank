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
import android.view.inputmethod.InputMethodManager
import android.widget.Toast
import androidx.compose.foundation.Image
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.graphics.drawable.toBitmap
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.thepatientzero.yank.R
import com.thepatientzero.yank.capture.SaveClipboardTileService
import com.thepatientzero.yank.ui.components.DrawnTick
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.performYankHaptic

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
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var keyboardEnabled by remember { mutableStateOf(isYankKeyboardEnabled(context)) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                val nowEnabled = isYankKeyboardEnabled(context)
                if (nowEnabled && !keyboardEnabled) {
                    performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                }
                keyboardEnabled = nowEnabled
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val appIconBitmap = remember(context) {
        context.packageManager.getApplicationIcon(context.applicationInfo)
            .toBitmap(192, 192)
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
                .padding(horizontal = 24.dp, vertical = 24.dp),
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

            YankWordmark(fontSize = 24.sp)

            Spacer(modifier = Modifier.height(40.dp))

            SetupOptionRow(
                title = "Enable the keyboard",
                actionLabel = "Enable",
                done = keyboardEnabled,
                onClick = {
                    context.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
                },
            )
            HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline)

            SetupOptionRow(
                title = "Add the Quick Settings tile",
                actionLabel = "Add",
                done = tileAdded,
                onClick = {
                    requestAddSaveClipboardTile(context) { added ->
                        if (added) {
                            onTileAdded()
                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        }
                    }
                },
            )
            HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline)

            SetupOptionRow(
                title = "Set up sync",
                actionLabel = "Set up",
                done = syncConnected,
                onClick = onOpenSync,
            )

            Spacer(modifier = Modifier.weight(1f))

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
                    .height(52.dp),
            ) {
                Text(
                    text = "Continue",
                    fontSize = 16.sp,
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
) {
    val yankColors = LocalYankColors.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .height(64.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = title,
            fontSize = 16.sp,
            color = MaterialTheme.colorScheme.onSurface,
        )
        if (done) {
            DrawnTick(
                color = yankColors.success,
                size = 22.dp,
                strokeWidth = 2.4.dp,
                animationKey = true,
            )
        } else {
            OutlinedButton(
                onClick = onClick,
                shape = RoundedCornerShape(YankRadius.md),
                modifier = Modifier
                    .widthIn(min = 96.dp)
                    .heightIn(min = 48.dp),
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

fun requestAddSaveClipboardTile(context: Context, onResult: (Boolean) -> Unit) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        val statusBar = context.getSystemService(StatusBarManager::class.java)
        if (statusBar != null) {
            statusBar.requestAddTileService(
                ComponentName(context, SaveClipboardTileService::class.java),
                context.getString(R.string.tile_save_clipboard),
                Icon.createWithResource(context, R.drawable.ic_tile_yank),
                context.mainExecutor,
            ) { resultCode ->
                val added = resultCode == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED ||
                    resultCode == StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED
                onResult(added)
            }
            return
        }
    }
    Toast.makeText(
        context,
        "Edit Quick Settings and drag Save clipboard into your tiles.",
        Toast.LENGTH_LONG,
    ).show()
}
