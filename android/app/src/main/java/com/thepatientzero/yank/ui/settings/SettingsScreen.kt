// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.settings

import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.OpenInNew
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.fragment.app.FragmentActivity
import com.thepatientzero.yank.BuildConfig
import com.thepatientzero.yank.data.AppLockTimeout
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.HistoryClipLimit
import com.thepatientzero.yank.data.PendingDeleteController
import com.thepatientzero.yank.data.RetentionPeriod
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.YankAccent
import com.thepatientzero.yank.data.YankSettings
import com.thepatientzero.yank.security.AppLockAvailability
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.CopiedCapsule
import com.thepatientzero.yank.ui.components.DrawnTick
import com.thepatientzero.yank.ui.components.YankWordmark
import com.thepatientzero.yank.ui.onboarding.TileAddOutcome
import com.thepatientzero.yank.ui.onboarding.requestAddSaveClipboardTile
import com.thepatientzero.yank.ui.theme.LocalHapticsEnabled
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val SETTINGS_TAG = "YankSettings"
private const val CAPSULE_DURATION_MS = 1500L
private const val PRIVACY_POLICY_URL = "https://github.com/koksalmehmet/yank/blob/main/PRIVACY.md"
private const val SUPPORT_URL = "https://github.com/koksalmehmet/yank/blob/main/SUPPORT.md"
private const val REPORT_ISSUE_URL = "https://github.com/koksalmehmet/yank/issues/new"

private data class PendingLimitConfirmation(
    val limit: HistoryClipLimit,
    val deletingCount: Int,
)

private data class PendingRetentionConfirmation(
    val retention: RetentionPeriod,
    val deletingCount: Int,
)

private enum class SettingsItemId(val section: String, val keywords: List<String>) {
    ACCENT(
        "General",
        listOf(
            "accent", "colour", "color", "theme", "amber", "terracotta",
            "rose", "plum", "indigo", "teal", "forest", "graphite",
        ),
    ),
    DYNAMIC_COLOR("General", listOf("dynamic colour", "dynamic color", "wallpaper", "material", "theme")),
    HAPTICS("General", listOf("haptics", "haptic feedback", "vibration", "touch")),
    APP_LOCK("General", listOf("lock yank", "biometric", "fingerprint", "face", "pin", "password", "privacy", "security")),
    APP_LOCK_TIMEOUT("General", listOf("require after", "lock", "timeout", "idle", "after", "privacy")),
    PAUSE_CAPTURE("Clipboard", listOf("pause capture", "resume", "record clipboard", "stop", "automatic", "clipboard")),
    CAPTURE_ON_OPEN("Clipboard", listOf("capture when yank opens", "foreground", "sensitive", "clipboard")),
    HISTORY_LIMIT("Clipboard", listOf("history limit", "keep", "capacity", "maximum clips", "count", "size")),
    RETENTION("Clipboard", listOf("keep clips for", "keep history", "retention", "expire", "auto-delete", "delete old copies", "age")),
    KEYBOARD("Clipboard", listOf("yank keyboard", "ime", "input method", "paste")),
    QUICK_TILE("Clipboard", listOf("quick settings tile", "save clipboard", "shade")),
    CLEAR_HISTORY("Clipboard", listOf("clear history", "delete all clips", "erase clipboard")),
    SYNC("Sync", listOf("your server", "sync", "account", "pair", "qr", "recovery key", "devices", "headers", "web", "inbox", "webhook", "disconnect")),
    ABOUT_VERSION("About", listOf("about yank", "version")),
    PRIVACY_POLICY("About", listOf("privacy policy", "data", "legal")),
    SUPPORT("About", listOf("support", "help", "guide", "docs")),
    REPORT_ISSUE("About", listOf("report an issue", "bug", "feedback", "github")),
    ;

    fun matches(normalizedQuery: String): Boolean {
        if (normalizedQuery.isEmpty()) return true
        if (section.lowercase().contains(normalizedQuery)) return true
        return keywords.any { it.contains(normalizedQuery) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    settings: YankSettings,
    settingsStore: SettingsStore,
    appLockManager: AppLockManager,
    repository: ClipRepository,
    pendingDeleteController: PendingDeleteController,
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

    var searchQuery by remember { mutableStateOf("") }
    var showHistoryLimitDialog by remember { mutableStateOf(false) }
    var showRetentionDialog by remember { mutableStateOf(false) }
    var showLockTimeoutDialog by remember { mutableStateOf(false) }
    var showClearDialog by remember { mutableStateOf(false) }
    var pendingLimitConfirm by remember { mutableStateOf<PendingLimitConfirmation?>(null) }
    var pendingRetentionConfirm by remember { mutableStateOf<PendingRetentionConfirmation?>(null) }

    var appLockError by remember { mutableStateOf<String?>(null) }
    var appLockNeedsSecuritySettings by remember { mutableStateOf(false) }
    var tileInlineHint by remember { mutableStateOf<String?>(null) }

    var capsuleVisible by remember { mutableStateOf(false) }
    var capsuleLabel by remember { mutableStateOf("Saved") }
    var capsuleIsError by remember { mutableStateOf(false) }
    var capsuleNonce by remember { mutableIntStateOf(0) }

    fun showCapsule(label: String, isError: Boolean = false) {
        capsuleLabel = label
        capsuleIsError = isError
        capsuleNonce += 1
    }

    LaunchedEffect(capsuleNonce) {
        if (capsuleNonce > 0) {
            capsuleVisible = true
            delay(CAPSULE_DURATION_MS)
            capsuleVisible = false
        }
    }

    fun openExternalLink(url: String) {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        runCatching { context.startActivity(intent) }
            .onFailure { error ->
                Log.w(SETTINGS_TAG, "Unable to open URL $url: ${error.message}")
                showCapsule("Could not open link", isError = true)
            }
    }

    fun chooseHistoryLimit(option: HistoryClipLimit) {
        showHistoryLimitDialog = false
        if (option == settings.historyLimit) return
        if (!option.isLowerThan(settings.historyLimit)) {
            settingsStore.setHistoryLimit(option)
            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
            return
        }
        scope.launch {
            val deleting = try {
                repository.countClipsExceedingLimit(option)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(SETTINGS_TAG, "Unable to count clips exceeding limit: ${error.message}", error)
                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                showCapsule("Could not check affected clips", isError = true)
                return@launch
            }
            if (deleting > 0) {
                pendingLimitConfirm = PendingLimitConfirmation(option, deleting)
            } else {
                settingsStore.setHistoryLimit(option)
                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
            }
        }
    }

    fun chooseRetention(option: RetentionPeriod) {
        showRetentionDialog = false
        if (option == settings.retention) return
        if (!option.isShorterThan(settings.retention)) {
            settingsStore.setRetention(option)
            performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
            return
        }
        scope.launch {
            val deleting = try {
                repository.countClipsOlderThan(option)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(SETTINGS_TAG, "Unable to count expired clips: ${error.message}", error)
                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                showCapsule("Could not check affected clips", isError = true)
                return@launch
            }
            if (deleting > 0) {
                pendingRetentionConfirm = PendingRetentionConfirmation(option, deleting)
            } else {
                settingsStore.setRetention(option)
                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
            }
        }
    }

    val normalizedQuery = searchQuery.trim().lowercase()
    val visibleItems = remember(normalizedQuery, settings.appLockEnabled) {
        SettingsItemId.entries.filter { item ->
            when (item) {
                SettingsItemId.DYNAMIC_COLOR ->
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && item.matches(normalizedQuery)
                SettingsItemId.APP_LOCK_TIMEOUT ->
                    (settings.appLockEnabled || normalizedQuery.isNotEmpty()) && item.matches(normalizedQuery)
                else -> item.matches(normalizedQuery)
            }
        }.toSet()
    }

    val showGeneral = listOf(
        SettingsItemId.ACCENT,
        SettingsItemId.DYNAMIC_COLOR,
        SettingsItemId.HAPTICS,
        SettingsItemId.APP_LOCK,
        SettingsItemId.APP_LOCK_TIMEOUT,
    ).any { it in visibleItems }

    val showClipboard = listOf(
        SettingsItemId.PAUSE_CAPTURE,
        SettingsItemId.CAPTURE_ON_OPEN,
        SettingsItemId.HISTORY_LIMIT,
        SettingsItemId.RETENTION,
        SettingsItemId.KEYBOARD,
        SettingsItemId.QUICK_TILE,
        SettingsItemId.CLEAR_HISTORY,
    ).any { it in visibleItems }

    val showSync = SettingsItemId.SYNC in visibleItems
    val showAbout = listOf(
        SettingsItemId.ABOUT_VERSION,
        SettingsItemId.PRIVACY_POLICY,
        SettingsItemId.SUPPORT,
        SettingsItemId.REPORT_ISSUE,
    ).any { it in visibleItems }

    val isDynamicActive = settings.useDynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S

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
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            Column(modifier = Modifier.fillMaxSize()) {
                SettingsSearchField(
                    query = searchQuery,
                    onQueryChange = { searchQuery = it },
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = YankSpace.xl, vertical = YankSpace.sm),
                )

                if (visibleItems.isEmpty()) {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(horizontal = YankSpace.xxxl),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = "No settings matching “${searchQuery.trim()}”",
                            fontSize = YankTypeScale.title,
                            color = yankColors.secondaryInk,
                            textAlign = TextAlign.Center,
                        )
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier
                            .fillMaxSize()
                            .navigationBarsPadding(),
                    ) {
                        if (showGeneral) {
                            item { SettingsSectionHeader("General") }

                            if (SettingsItemId.ACCENT in visibleItems) {
                                item {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = YankSpace.xl, vertical = YankSpace.lg),
                                    ) {
                                        Text(
                                            text = "Accent",
                                            fontSize = YankTypeScale.title,
                                            color = MaterialTheme.colorScheme.onSurface,
                                        )
                                        Spacer(modifier = Modifier.height(YankSpace.xs))
                                        Row(
                                            modifier = Modifier
                                                .horizontalScroll(rememberScrollState())
                                                .selectableGroup(),
                                            horizontalArrangement = Arrangement.spacedBy(0.dp),
                                        ) {
                                            for (accent in YankAccent.entries) {
                                                val selected = !isDynamicActive && settings.accent == accent
                                                Box(
                                                    modifier = Modifier
                                                        .size(YankControlTarget.touch)
                                                        .clip(CircleShape)
                                                        .selectable(
                                                            selected = selected,
                                                            role = Role.RadioButton,
                                                            onClick = {
                                                                settingsStore.setUseDynamicColor(false)
                                                                settingsStore.setAccent(accent)
                                                                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                            },
                                                        )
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
                                                                    Modifier.border(
                                                                        2.5.dp,
                                                                        MaterialTheme.colorScheme.onSurface,
                                                                        CircleShape,
                                                                    )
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
                            }

                            if (SettingsItemId.DYNAMIC_COLOR in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = { Text("Dynamic colour") },
                                        supportingContent = { Text("Match system wallpaper colours") },
                                        trailingContent = {
                                            Switch(
                                                checked = settings.useDynamicColor,
                                                onCheckedChange = { enabled ->
                                                    settingsStore.setUseDynamicColor(enabled)
                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                },
                                            )
                                        },
                                    )
                                }
                            }

                            if (SettingsItemId.HAPTICS in visibleItems) {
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
                            }

                            if (SettingsItemId.APP_LOCK in visibleItems) {
                                item {
                                    Column(modifier = Modifier.fillMaxWidth()) {
                                        ListItem(
                                            headlineContent = { Text("Lock Yank") },
                                            trailingContent = {
                                                Switch(
                                                    checked = settings.appLockEnabled,
                                                    onCheckedChange = { enabled ->
                                                        if (enabled) {
                                                            val (availability, reason) = appLockManager.checkAvailability()
                                                            if (availability == AppLockAvailability.AVAILABLE) {
                                                                appLockError = null
                                                                appLockNeedsSecuritySettings = false
                                                                appLockManager.applySettings(true, settings.appLockTimeout)
                                                                performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                            } else {
                                                                appLockError = reason
                                                                appLockNeedsSecuritySettings =
                                                                    availability == AppLockAvailability.NONE_ENROLLED
                                                                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                                            }
                                                        } else {
                                                            val activity = context.findFragmentActivity()
                                                            if (activity == null) {
                                                                appLockError = "Could not verify your identity."
                                                                appLockNeedsSecuritySettings = false
                                                                return@Switch
                                                            }
                                                            appLockManager.authenticateToDisable(activity) { disabled, error ->
                                                                if (disabled) {
                                                                    appLockError = null
                                                                    appLockNeedsSecuritySettings = false
                                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                                } else if (error != null) {
                                                                    appLockError = error
                                                                    appLockNeedsSecuritySettings = false
                                                                }
                                                            }
                                                        }
                                                    },
                                                )
                                            },
                                        )
                                        if (appLockError != null) {
                                            Column(
                                                modifier = Modifier
                                                    .fillMaxWidth()
                                                    .padding(
                                                        start = YankSpace.xl,
                                                        end = YankSpace.xl,
                                                        bottom = YankSpace.sm,
                                                    ),
                                                verticalArrangement = Arrangement.spacedBy(YankSpace.xs),
                                            ) {
                                                Text(
                                                    text = appLockError.orEmpty(),
                                                    fontSize = YankTypeScale.body,
                                                    color = yankColors.danger,
                                                )
                                                if (appLockNeedsSecuritySettings) {
                                                    TextButton(
                                                        onClick = {
                                                            runCatching {
                                                                context.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS))
                                                            }.onFailure { error ->
                                                                Log.w(SETTINGS_TAG, "Unable to open security settings: ${error.message}")
                                                            }
                                                        },
                                                    ) {
                                                        Text("Open settings")
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            if (SettingsItemId.APP_LOCK_TIMEOUT in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = {
                                            Text(
                                                text = "Require after",
                                                color = if (settings.appLockEnabled) {
                                                    MaterialTheme.colorScheme.onSurface
                                                } else {
                                                    yankColors.secondaryInk
                                                },
                                            )
                                        },
                                        supportingContent = {
                                            Text(
                                                if (settings.appLockEnabled) {
                                                    settings.appLockTimeout.label
                                                } else {
                                                    "Available when Lock Yank is on"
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
                                        modifier = Modifier.clickable(enabled = settings.appLockEnabled) {
                                            showLockTimeoutDialog = true
                                        },
                                    )
                                }
                            }
                        }

                        if (showClipboard) {
                            if (showGeneral) {
                                item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                            }
                            item { SettingsSectionHeader("Clipboard") }

                            if (SettingsItemId.PAUSE_CAPTURE in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = { Text("Pause capture") },
                                        supportingContent = {
                                            Text("Stop automatic capture until you resume; manual saves still work")
                                        },
                                        trailingContent = {
                                            Switch(
                                                checked = settings.capturePaused,
                                                onCheckedChange = { paused ->
                                                    settingsStore.setCapturePaused(paused)
                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                },
                                            )
                                        },
                                    )
                                }
                            }

                            if (SettingsItemId.CAPTURE_ON_OPEN in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = {
                                            Text(
                                                text = "Capture when Yank opens",
                                                color = if (settings.capturePaused) {
                                                    yankColors.secondaryInk
                                                } else {
                                                    MaterialTheme.colorScheme.onSurface
                                                },
                                            )
                                        },
                                        supportingContent = {
                                            Text(
                                                if (settings.capturePaused) {
                                                    "Paused"
                                                } else {
                                                    "Sensitive copies are never saved"
                                                },
                                            )
                                        },
                                        trailingContent = {
                                            Switch(
                                                checked = settings.captureOnOpen,
                                                enabled = !settings.capturePaused,
                                                onCheckedChange = { enabled ->
                                                    settingsStore.setCaptureOnOpen(enabled)
                                                    performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                },
                                            )
                                        },
                                    )
                                }
                            }

                            if (SettingsItemId.HISTORY_LIMIT in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = { Text("History limit") },
                                        supportingContent = { Text(settings.historyLimit.label) },
                                        trailingContent = {
                                            Icon(
                                                Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                                                contentDescription = null,
                                                tint = yankColors.secondaryInk,
                                            )
                                        },
                                        modifier = Modifier.clickable { showHistoryLimitDialog = true },
                                    )
                                }
                            }

                            if (SettingsItemId.RETENTION in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = { Text("Keep clips for") },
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
                            }

                            if (SettingsItemId.KEYBOARD in visibleItems) {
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
                            }

                            if (SettingsItemId.QUICK_TILE in visibleItems) {
                                item {
                                    ListItem(
                                        headlineContent = { Text("Quick Settings tile") },
                                        supportingContent = {
                                            Text(
                                                tileInlineHint
                                                    ?: if (settings.tileAdded) "Added" else "Save clipboard from anywhere",
                                            )
                                        },
                                        trailingContent = {
                                            if (settings.tileAdded) {
                                                DrawnTick(
                                                    color = yankColors.success,
                                                    size = 18.dp,
                                                    strokeWidth = 2.dp,
                                                    animationKey = 1,
                                                    modifier = Modifier.semantics { contentDescription = "Added" },
                                                )
                                            } else {
                                                Icon(
                                                    Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                                                    contentDescription = null,
                                                    tint = yankColors.secondaryInk,
                                                )
                                            }
                                        },
                                        modifier = Modifier.clickable {
                                            tileInlineHint = null
                                            requestAddSaveClipboardTile(context) { outcome ->
                                                when (outcome) {
                                                    TileAddOutcome.ADDED -> {
                                                        settingsStore.setTileAdded(true)
                                                        performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                                                        showCapsule("Tile added")
                                                    }
                                                    TileAddOutcome.ALREADY_ADDED -> {
                                                        settingsStore.setTileAdded(true)
                                                        performYankHaptic(view, hapticsEnabled, YankHaptic.TAP)
                                                        showCapsule("Tile already added")
                                                    }
                                                    TileAddOutcome.NOT_ADDED -> Unit
                                                    TileAddOutcome.MANUAL_HINT -> {
                                                        tileInlineHint =
                                                            "Edit Quick Settings and drag Save clipboard into your tiles."
                                                    }
                                                }
                                            }
                                        },
                                    )
                                }
                            }

                            if (SettingsItemId.CLEAR_HISTORY in visibleItems) {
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
                            }
                        }

                        if (showSync) {
                            if (showGeneral || showClipboard) {
                                item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                            }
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
                        }

                        if (showAbout) {
                            if (showGeneral || showClipboard || showSync) {
                                item { HorizontalDivider(thickness = YankHairline.width, color = yankColors.hairline) }
                            }
                            item { SettingsSectionHeader("About") }

                            if (SettingsItemId.ABOUT_VERSION in visibleItems) {
                                item {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = YankSpace.xl, vertical = YankSpace.xl),
                                        verticalArrangement = Arrangement.spacedBy(YankSpace.xs),
                                    ) {
                                        YankWordmark(
                                            fontSize = YankTypeScale.display,
                                            pulseKey = settings.accent.ordinal,
                                        )
                                        Text(
                                            text = "Version ${BuildConfig.VERSION_NAME}",
                                            fontSize = YankTypeScale.input,
                                            color = yankColors.secondaryInk,
                                        )
                                    }
                                }
                            }

                            if (SettingsItemId.PRIVACY_POLICY in visibleItems) {
                                item {
                                    AboutLinkRow(
                                        title = "Privacy policy",
                                        onClick = { openExternalLink(PRIVACY_POLICY_URL) },
                                    )
                                }
                            }

                            if (SettingsItemId.SUPPORT in visibleItems) {
                                item {
                                    AboutLinkRow(
                                        title = "Support",
                                        onClick = { openExternalLink(SUPPORT_URL) },
                                    )
                                }
                            }

                            if (SettingsItemId.REPORT_ISSUE in visibleItems) {
                                item {
                                    AboutLinkRow(
                                        title = "Report an issue",
                                        onClick = { openExternalLink(REPORT_ISSUE_URL) },
                                    )
                                }
                            }
                        }
                    }
                }
            }

            CopiedCapsule(
                visible = capsuleVisible,
                label = capsuleLabel,
                nonce = capsuleNonce,
                isError = capsuleIsError,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = YankSpace.md),
            )
        }
    }

    if (showHistoryLimitDialog) {
        val visibleLimitOptions = HistoryClipLimit.entries.filter {
            it != HistoryClipLimit.UNLIMITED || settings.historyLimit == HistoryClipLimit.UNLIMITED
        }
        AlertDialog(
            onDismissRequest = { showHistoryLimitDialog = false },
            title = { Text("History limit") },
            text = {
                Column {
                    for (option in visibleLimitOptions) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { chooseHistoryLimit(option) }
                                .padding(vertical = YankSpace.xs),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = settings.historyLimit == option,
                                onClick = { chooseHistoryLimit(option) },
                            )
                            Spacer(modifier = Modifier.width(YankSpace.md))
                            Text(option.label)
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { showHistoryLimitDialog = false }) {
                    Text("Close")
                }
            },
        )
    }

    val limitConfirm = pendingLimitConfirm
    if (limitConfirm != null) {
        val countNoun = if (limitConfirm.deletingCount == 1) {
            "1 oldest clip"
        } else {
            "${limitConfirm.deletingCount} oldest clips"
        }
        AlertDialog(
            onDismissRequest = { pendingLimitConfirm = null },
            title = { Text("Reduce history limit?") },
            text = {
                Text(
                    "This permanently deletes $countNoun on this phone to fit ${limitConfirm.limit.label}. " +
                        "Pinned, bookmarked, and tagged clips are kept.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val chosen = limitConfirm.limit
                        pendingLimitConfirm = null
                        scope.launch {
                            try {
                                if (!repository.pruneHistory(settings.retention, chosen)) {
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                    showCapsule("Could not apply history limit", isError = true)
                                    return@launch
                                }
                                settingsStore.setHistoryLimit(chosen)
                                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SETTINGS_TAG, "Unable to prune clips for new history limit: ${error.message}", error)
                                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                showCapsule("Could not apply history limit", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Delete clips", color = yankColors.danger)
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingLimitConfirm = null }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showRetentionDialog) {
        AlertDialog(
            onDismissRequest = { showRetentionDialog = false },
            title = { Text("Keep clips for") },
            text = {
                Column {
                    for (option in RetentionPeriod.entries) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { chooseRetention(option) }
                                .padding(vertical = YankSpace.xs),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = settings.retention == option,
                                onClick = { chooseRetention(option) },
                            )
                            Spacer(modifier = Modifier.width(YankSpace.md))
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

    val retentionConfirm = pendingRetentionConfirm
    if (retentionConfirm != null) {
        val countNoun = if (retentionConfirm.deletingCount == 1) {
            "1 clip"
        } else {
            "${retentionConfirm.deletingCount} clips"
        }
        AlertDialog(
            onDismissRequest = { pendingRetentionConfirm = null },
            title = { Text("Delete clips older than ${retentionConfirm.retention.label}?") },
            text = {
                Text(
                    "This permanently deletes $countNoun older than ${retentionConfirm.retention.label} on this phone. " +
                        "Pinned, bookmarked, and tagged clips are kept.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val chosen = retentionConfirm.retention
                        pendingRetentionConfirm = null
                        scope.launch {
                            try {
                                if (!repository.pruneHistory(chosen, settings.historyLimit)) {
                                    performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                    showCapsule("Could not apply retention limit", isError = true)
                                    return@launch
                                }
                                settingsStore.setRetention(chosen)
                                performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SETTINGS_TAG, "Unable to prune expired clips: ${error.message}", error)
                                performYankHaptic(view, hapticsEnabled, YankHaptic.REJECT)
                                showCapsule("Could not apply retention limit", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Delete clips", color = yankColors.danger)
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingRetentionConfirm = null }) {
                    Text("Cancel")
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
                                .padding(vertical = YankSpace.xs),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            RadioButton(
                                selected = settings.appLockTimeout == option,
                                onClick = {
                                    appLockManager.setTimeout(option)
                                    showLockTimeoutDialog = false
                                },
                            )
                            Spacer(modifier = Modifier.width(YankSpace.md))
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
            title = {
                Text(
                    if (syncState.connected) {
                        "Clear history across devices?"
                    } else {
                        "Clear all clips on this phone?"
                    },
                )
            },
            text = {
                Text(
                    if (syncState.connected) {
                        "This permanently deletes every clip, including pinned clips, on this phone and on your synced devices as they sync."
                    } else {
                        "This permanently deletes every clip, including pinned clips, on this phone."
                    },
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showClearDialog = false
                        scope.launch {
                            pendingDeleteController.clearPendingState()
                            syncEngine.clearHistoryAcrossDevices()
                            performYankHaptic(view, hapticsEnabled, YankHaptic.CONFIRM)
                        }
                    },
                ) {
                    Text("Clear history", color = yankColors.danger)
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
private fun SettingsSearchField(
    query: String,
    onQueryChange: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val yankColors = LocalYankColors.current
    Surface(
        modifier = modifier.heightIn(min = YankControlTarget.touch),
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = YankSpace.xl,
                    end = if (query.isNotEmpty()) YankSpace.xs else YankSpace.xl,
                    top = YankSpace.xs,
                    bottom = YankSpace.xs,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(YankSpace.lg),
        ) {
            Icon(
                imageVector = Icons.Outlined.Search,
                contentDescription = null,
                tint = yankColors.secondaryInk,
                modifier = Modifier.size(20.dp),
            )
            Box(
                modifier = Modifier.weight(1f),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (query.isEmpty()) {
                    Text(
                        text = "Search settings",
                        fontSize = YankTypeScale.title,
                        color = yankColors.secondaryInk,
                    )
                }
                BasicTextField(
                    value = query,
                    onValueChange = onQueryChange,
                    singleLine = true,
                    textStyle = TextStyle(
                        fontSize = YankTypeScale.title,
                        color = MaterialTheme.colorScheme.onSurface,
                    ),
                    cursorBrush = SolidColor(yankColors.accentForeground),
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { contentDescription = "Search settings" },
                )
            }
            if (query.isNotEmpty()) {
                IconButton(
                    onClick = { onQueryChange("") },
                    modifier = Modifier.size(YankControlTarget.touch),
                ) {
                    Icon(
                        imageVector = Icons.Outlined.Close,
                        contentDescription = "Clear search",
                        tint = yankColors.secondaryInk,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun AboutLinkRow(
    title: String,
    onClick: () -> Unit,
) {
    val yankColors = LocalYankColors.current
    ListItem(
        headlineContent = { Text(title) },
        trailingContent = {
            Icon(
                imageVector = Icons.AutoMirrored.Outlined.OpenInNew,
                contentDescription = null,
                tint = yankColors.secondaryInk,
                modifier = Modifier.size(18.dp),
            )
        },
        modifier = Modifier.clickable(onClick = onClick),
    )
}

@Composable
private fun SettingsSectionHeader(title: String) {
    val yankColors = LocalYankColors.current
    Text(
        text = title,
        fontSize = YankTypeScale.body,
        fontWeight = FontWeight.SemiBold,
        color = yankColors.secondaryInk,
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                start = YankSpace.xl,
                end = YankSpace.xl,
                top = YankSpace.xl,
                bottom = YankSpace.xs,
            ),
    )
}

private tailrec fun Context.findFragmentActivity(): FragmentActivity? = when (this) {
    is FragmentActivity -> this
    is ContextWrapper -> baseContext.findFragmentActivity()
    else -> null
}
