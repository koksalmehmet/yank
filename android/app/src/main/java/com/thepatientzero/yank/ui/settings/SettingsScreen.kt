// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.settings

import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.os.Build
import android.provider.Settings
import android.widget.Toast
import androidx.fragment.app.FragmentActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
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
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.thepatientzero.yank.BuildConfig
import com.thepatientzero.yank.data.AppLockTimeout
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.RetentionPeriod
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.YankAccent
import com.thepatientzero.yank.data.YankSettings
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.onboarding.requestAddSaveClipboardTile
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    settings: YankSettings,
    settingsStore: SettingsStore,
    appLockManager: AppLockManager,
    repository: ClipRepository,
    syncEngine: SyncEngine,
    syncState: SyncUiState,
    onBack: () -> Unit,
    onOpenSync: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val yankColors = LocalYankColors.current
    val hapticsEnabled = LocalHapticsEnabled.current

    var showRetentionDialog by remember { mutableStateOf(false) }
    var showLockTimeoutDialog by remember { mutableStateOf(false) }
    var showClearDialog by remember { mutableStateOf(false) }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.surface,
        topBar = {
            TopAppBar(
                title = { Text("Settings") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back")
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.surface,
                ),
            )
        },
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .navigationBarsPadding(),
        ) {
            item { SettingsSectionHeader("General") }

            item {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                ) {
                    Text(
                        text = "Accent",
                        fontSize = 16.sp,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    Spacer(modifier = Modifier.height(YankSpace.xs))
                    Row(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(0.dp),
                    ) {
                        for (accent in YankAccent.entries) {
                            val selected = settings.accent == accent
                            Box(
                                modifier = Modifier
                                    .size(48.dp)
                                    .clip(CircleShape)
                                    .clickable {
                                        settingsStore.setAccent(accent)
                                        if (accent != YankAccent.AMBER) {
                                            settingsStore.setUseDynamicColor(false)
                                        }
                                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                    }
                                    .semantics { contentDescription = accent.label },
                                contentAlignment = Alignment.Center,
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(36.dp)
                                        .clip(CircleShape)
                                        .background(Color(accent.fillRgb))
                                        .then(
                                            if (selected) {
                                                Modifier.border(2.5.dp, MaterialTheme.colorScheme.onSurface, CircleShape)
                                            } else {
                                                Modifier
                                            },
                                        ),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    if (selected) {
                                        Icon(
                                            imageVector = Icons.Outlined.Check,
                                            contentDescription = null,
                                            tint = Color(accent.onAccentRgb),
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                item {
                    ListItem(
                        headlineContent = { Text("Dynamic colour") },
                        supportingContent = { Text("Match system wallpaper colours") },
                        trailingContent = {
                            Switch(
                                checked = settings.useDynamicColor,
                                onCheckedChange = { enabled ->
                                    settingsStore.setUseDynamicColor(enabled)
                                    if (enabled) settingsStore.setAccent(YankAccent.AMBER)
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                },
                            )
                        },
                    )
                }
            }

            item {
                ListItem(
                    headlineContent = { Text("Haptics") },
                    trailingContent = {
                        Switch(
                            checked = settings.hapticsEnabled,
                            onCheckedChange = { enabled ->
                                settingsStore.setHapticsEnabled(enabled)
                                if (enabled) performYankHaptic(view, true, YankHaptic.TAP)
                            },
                        )
                    },
                )
            }

            item {
                ListItem(
                    headlineContent = { Text("Keep history") },
                    supportingContent = { Text(settings.retention.label) },
                    trailingContent = {
                        Icon(
                            Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                            contentDescription = null,
                            tint = yankColors.secondaryInk,
                        )
                    },
                    modifier = Modifier.clickable { showRetentionDialog = true },
                )
            }

            item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
            item { SettingsSectionHeader("Privacy") }

            item {
                ListItem(
                    headlineContent = { Text("Lock Yank") },
                    trailingContent = {
                        Switch(
                            checked = settings.appLockEnabled,
                            onCheckedChange = { enabled ->
                                if (enabled) {
                                    appLockManager.applySettings(true, settings.appLockTimeout)
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                } else {
                                    val activity = context.findFragmentActivity()
                                    if (activity == null) {
                                        Toast.makeText(context, "Could not verify your identity.", Toast.LENGTH_SHORT).show()
                                        return@Switch
                                    }
                                    appLockManager.authenticateToDisable(activity) { disabled, error ->
                                        if (disabled) {
                                            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                        } else if (error != null) {
                                            Toast.makeText(context, error, Toast.LENGTH_SHORT).show()
                                        }
                                    }
                                }
                            },
                        )
                    },
                )
            }

            if (settings.appLockEnabled) {
                item {
                    ListItem(
                        headlineContent = { Text("Require after") },
                        supportingContent = { Text(settings.appLockTimeout.label) },
                        trailingContent = {
                            Icon(
                                Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                                contentDescription = null,
                                tint = yankColors.secondaryInk,
                            )
                        },
                        modifier = Modifier.clickable { showLockTimeoutDialog = true },
                    )
                }
            }

            item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
            item { SettingsSectionHeader("Clipboard") }

            item {
                ListItem(
                    headlineContent = { Text("Capture when Yank opens") },
                    supportingContent = { Text("Sensitive copies are never saved") },
                    trailingContent = {
                        Switch(
                            checked = settings.captureOnOpen,
                            onCheckedChange = { enabled ->
                                settingsStore.setCaptureOnOpen(enabled)
                                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                            },
                        )
                    },
                )
            }

            item {
                ListItem(
                    headlineContent = { Text("Yank keyboard") },
                    supportingContent = { Text("Open system keyboard settings") },
                    trailingContent = {
                        Icon(
                            Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                            contentDescription = null,
                            tint = yankColors.secondaryInk,
                        )
                    },
                    modifier = Modifier.clickable {
                        context.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS))
                    },
                )
            }

            item {
                ListItem(
                    headlineContent = { Text("Quick Settings tile") },
                    supportingContent = { Text("Save clipboard from anywhere") },
                    trailingContent = {
                        Icon(
                            Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                            contentDescription = null,
                            tint = yankColors.secondaryInk,
                        )
                    },
                    modifier = Modifier.clickable {
                        requestAddSaveClipboardTile(context) {}
                    },
                )
            }

            item {
                ListItem(
                    headlineContent = {
                        Text(
                            text = "Clear history",
                            color = yankColors.danger,
                        )
                    },
                    modifier = Modifier.clickable { showClearDialog = true },
                )
            }

            item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
            item { SettingsSectionHeader("Sync") }

            item {
                ListItem(
                    headlineContent = { Text("Your server") },
                    supportingContent = {
                        Text(
                            if (syncState.connected) {
                                "${syncState.statusText} · ${syncState.serverAddress}"
                            } else {
                                "Off"
                            },
                        )
                    },
                    trailingContent = {
                        Icon(
                            Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                            contentDescription = null,
                            tint = yankColors.secondaryInk,
                        )
                    },
                    modifier = Modifier.clickable(onClick = onOpenSync),
                )
            }

            item { HorizontalDivider(thickness = 0.5.dp, color = yankColors.hairline) }
            item { SettingsSectionHeader("About") }

            item {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    YankWordmark(
                        fontSize = 24.sp,
                        pulseKey = settings.accent,
                    )
                    Text(
                        text = "Version ${BuildConfig.VERSION_NAME}",
                        fontSize = 14.sp,
                        color = yankColors.secondaryInk,
                    )
                }
            }
        }
    }

    if (showRetentionDialog) {
        AlertDialog(
            onDismissRequest = { showRetentionDialog = false },
            title = { Text("Keep history") },
            text = {
                Column {
                    for (option in RetentionPeriod.entries) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    settingsStore.setRetention(option)
                                    showRetentionDialog = false
                                    scope.launch { repository.pruneByRetention(option) }
                                }
                                .padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = settings.retention == option,
                                onClick = {
                                    settingsStore.setRetention(option)
                                    showRetentionDialog = false
                                    scope.launch { repository.pruneByRetention(option) }
                                },
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                            Text(option.label)
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showRetentionDialog = false }) {
                    Text("Close")
                }
            },
        )
    }

    if (showLockTimeoutDialog) {
        AlertDialog(
            onDismissRequest = { showLockTimeoutDialog = false },
            title = { Text("Require after") },
            text = {
                Column {
                    for (option in AppLockTimeout.entries) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    appLockManager.setTimeout(option)
                                    showLockTimeoutDialog = false
                                }
                                .padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = settings.appLockTimeout == option,
                                onClick = {
                                    appLockManager.setTimeout(option)
                                    showLockTimeoutDialog = false
                                },
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                            Text(option.label)
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showLockTimeoutDialog = false }) {
                    Text("Close")
                }
            },
        )
    }

    if (showClearDialog) {
        AlertDialog(
            onDismissRequest = { showClearDialog = false },
            title = { Text("Clear history?") },
            text = { Text("This deletes all clips on this phone and synced devices.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        showClearDialog = false
                        scope.launch {
                            syncEngine.clearHistoryAcrossDevices()
                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        }
                    },
                ) {
                    Text("Clear", color = yankColors.danger)
                }
            },
            dismissButton = {
                TextButton(onClick = { showClearDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }
}

@Composable
private fun SettingsSectionHeader(title: String) {
    val yankColors = LocalYankColors.current
    Text(
        text = title,
        fontSize = 13.sp,
        fontWeight = FontWeight.SemiBold,
        color = yankColors.accentForeground,
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 16.dp, end = 16.dp, top = 16.dp, bottom = 4.dp),
    )
}

private tailrec fun Context.findFragmentActivity(): FragmentActivity? = when (this) {
    is FragmentActivity -> this
    is ContextWrapper -> baseContext.findFragmentActivity()
    else -> null
}
