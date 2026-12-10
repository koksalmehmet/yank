// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.settings

import android.Manifest
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.thepatientzero.yank.BuildConfig
import com.thepatientzero.yank.data.AiProvider
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.PendingDeleteController
import com.thepatientzero.yank.data.RetentionPeriod
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.YankSettings
import com.thepatientzero.yank.security.AppLockAvailability
import com.thepatientzero.yank.security.AppLockManager
import com.thepatientzero.yank.speech.hasMicrophonePermission
import com.thepatientzero.yank.sync.NoticeNotifier
import com.thepatientzero.yank.sync.SyncEngine
import com.thepatientzero.yank.sync.SyncUiState
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankChoiceRow
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankSwitch
import com.thepatientzero.yank.ui.components.YankToast
import com.thepatientzero.yank.ui.onboarding.TileAddOutcome
import com.thepatientzero.yank.ui.onboarding.isYankKeyboardEnabled
import com.thepatientzero.yank.ui.onboarding.requestAddSaveClipboardTile
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHaptic
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.performYankHaptic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val SETTINGS_TAG = "YankSettings"
private const val TOAST_DURATION_MS = 1500L
private const val PRIVACY_POLICY_URL = "https://github.com/koksalmehmet/yank/blob/main/PRIVACY.md"
private const val SUPPORT_URL = "https://github.com/koksalmehmet/yank/blob/main/SUPPORT.md"
private const val REPORT_ISSUE_URL = "https://github.com/koksalmehmet/yank/issues/new"
private val TOP_BAR_HEIGHT = 52.dp
private val TOP_BAR_SIDE = 72.dp
private val TOAST_BOTTOM = 48.dp

/** What "Empty the clipboard in" offers, in seconds. The synced value may be any number up to an hour. */
private val AUTO_CLEAR_OPTIONS = listOf(
    0 to "Never",
    30 to "30 seconds",
    60 to "1 minute",
    300 to "5 minutes",
    900 to "15 minutes",
    3600 to "1 hour",
)

private fun autoClearLabel(seconds: Int): String =
    AUTO_CLEAR_OPTIONS.firstOrNull { it.first == seconds }?.second ?: "$seconds seconds"

private data class PendingRetentionConfirmation(
    val retention: RetentionPeriod,
    val deletingCount: Int,
)

/** The four pages Settings opens from its top rows, in the order every client shows them. */
private enum class SettingsPage(val title: String) {
    GENERAL("General"),
    HISTORY("History"),
    DEVICES("Devices"),
    COMMANDS("Commands"),
}

private data class AppLockProblem(val message: String, val offersSecuritySettings: Boolean)

@Composable
fun SettingsScreen(
    settings: YankSettings,
    settingsStore: SettingsStore,
    appLockManager: AppLockManager,
    repository: ClipRepository,
    pendingDeleteController: PendingDeleteController,
    syncEngine: SyncEngine,
    syncState: SyncUiState,
    aiProvider: AiProvider,
    onBack: () -> Unit,
    onOpenDevices: () -> Unit,
    onOpenSpeech: () -> Unit,
    onOpenTypeOn: () -> Unit,
    onOpenMeetings: () -> Unit,
    onOpenDigest: () -> Unit,
    onAddDevice: () -> Unit,
) {
    val context = LocalContext.current
    val view = LocalView.current
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current

    var page by rememberSaveable { mutableStateOf<SettingsPage?>(null) }
    val scrollState = rememberScrollState()
    BackHandler(enabled = page != null) { page = null }
    LaunchedEffect(page) { scrollState.scrollTo(0) }

    var showRetentionDialog by remember { mutableStateOf(false) }
    var showClearDialog by remember { mutableStateOf(false) }
    var showAutoClearDialog by remember { mutableStateOf(false) }
    var showProviderDialog by remember { mutableStateOf(false) }
    val providerConfig by aiProvider.config.collectAsState()
    var noticesOn by remember { mutableStateOf(NoticeNotifier.canNotify(context)) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { noticesOn = NoticeNotifier.canNotify(context) }

    fun openNoticeSettings() {
        context.startActivity(
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName),
        )
    }

    val noticePermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) noticesOn = NoticeNotifier.canNotify(context) else openNoticeSettings()
    }
    var showAbout by remember { mutableStateOf(false) }
    var pendingRetentionConfirm by remember { mutableStateOf<PendingRetentionConfirmation?>(null) }
    var appLockProblem by remember { mutableStateOf<AppLockProblem?>(null) }
    var tileHint by remember { mutableStateOf<String?>(null) }

    var toastVisible by remember { mutableStateOf(false) }
    var toastLabel by remember { mutableStateOf("") }
    var toastIsError by remember { mutableStateOf(false) }
    var toastNonce by remember { mutableIntStateOf(0) }

    fun showToast(label: String, isError: Boolean = false) {
        toastLabel = label
        toastIsError = isError
        toastNonce += 1
    }

    LaunchedEffect(toastNonce) {
        if (toastNonce > 0) {
            toastVisible = true
            delay(TOAST_DURATION_MS)
            toastVisible = false
        }
    }

    fun applyRetention(option: RetentionPeriod) {
        settingsStore.setRetention(option)
        syncEngine.requestBackgroundSync()
    }

    fun chooseRetention(option: RetentionPeriod) {
        showRetentionDialog = false
        if (option == settings.retention) return
        if (!option.isShorterThan(settings.retention)) {
            applyRetention(option)
            performYankHaptic(view, YankHaptic.TAP)
            return
        }
        scope.launch {
            val deleting = try {
                repository.countClipsOlderThan(option)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(SETTINGS_TAG, "Unable to count expired clips: ${error.message}", error)
                performYankHaptic(view, YankHaptic.REJECT)
                showToast("Could not check affected clips", isError = true)
                return@launch
            }
            if (deleting > 0) {
                pendingRetentionConfirm = PendingRetentionConfirmation(option, deleting)
            } else {
                applyRetention(option)
                performYankHaptic(view, YankHaptic.TAP)
            }
        }
    }

    fun setAppLock(enabled: Boolean) {
        if (enabled) {
            val (availability, reason) = appLockManager.checkAvailability()
            if (availability == AppLockAvailability.AVAILABLE) {
                appLockProblem = null
                appLockManager.applySettings(true, settings.appLockTimeout)
                performYankHaptic(view, YankHaptic.TAP)
            } else {
                appLockProblem = AppLockProblem(
                    message = reason ?: "Require screen lock is not available on this phone.",
                    offersSecuritySettings = availability == AppLockAvailability.NONE_ENROLLED,
                )
                performYankHaptic(view, YankHaptic.REJECT)
            }
            return
        }
        val activity = context.findFragmentActivity()
        if (activity == null) {
            appLockProblem = AppLockProblem("Could not verify your identity.", offersSecuritySettings = false)
            return
        }
        appLockManager.authenticateToDisable(activity) { disabled, error ->
            if (disabled) {
                appLockProblem = null
                performYankHaptic(view, YankHaptic.TAP)
            } else if (error != null) {
                appLockProblem = AppLockProblem(error, offersSecuritySettings = false)
            }
        }
    }

    fun openExternalLink(url: String) {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        runCatching { context.startActivity(intent) }
            .onFailure { error ->
                Log.w(SETTINGS_TAG, "Unable to open URL $url: ${error.message}")
                showToast("Could not open link", isError = true)
            }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.canvas),
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(TOP_BAR_HEIGHT)
                    .padding(horizontal = YankSpace.s2),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                    if (page != null) {
                        IconButton(onClick = { page = null }) {
                            Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back to Settings")
                        }
                    }
                }
                Text(
                    text = page?.title ?: "Settings",
                    style = MaterialTheme.typography.titleMedium,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.weight(1f),
                )
                YankSecondaryButton(onClick = onBack, modifier = Modifier.padding(end = YankSpace.s2)) {
                    Text(
                        text = "Done",
                        fontSize = YankType.body,
                        fontWeight = FontWeight.Bold,
                        color = colors.text,
                    )
                }
            }

            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(scrollState)
                    .navigationBarsPadding(),
            ) {
                Spacer(modifier = Modifier.height(YankSpace.s3))
                when (page) {
                    null -> {
                        GroupCard {
                            SettingsPage.entries.forEachIndexed { index, entry ->
                                GroupRow(
                                    title = entry.title,
                                    showChevron = true,
                                    divider = index < SettingsPage.entries.lastIndex,
                                    onClick = { page = entry },
                                )
                            }
                        }
                        Spacer(modifier = Modifier.height(YankSpace.s3))
                        GroupCard {
                            GroupRow(
                                title = "About Yank",
                                showChevron = true,
                                divider = false,
                                onClick = { showAbout = true },
                            )
                        }
                    }

                    SettingsPage.GENERAL -> {
                        GroupCard {
                            GroupRow(
                                title = "Yank keyboard",
                                value = if (isYankKeyboardEnabled(context)) "On" else "Off",
                                showChevron = true,
                                onClick = { context.startActivity(Intent(Settings.ACTION_INPUT_METHOD_SETTINGS)) },
                            )
                            GroupRow(
                                title = "Notices from your devices",
                                value = if (noticesOn) "On" else "Off",
                                showChevron = true,
                                onClick = {
                                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !noticesOn) {
                                        noticePermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                                    } else {
                                        openNoticeSettings()
                                    }
                                },
                            )
                            GroupRow(
                                title = "Require screen lock",
                                trailing = {
                                    YankSwitch(checked = settings.appLockEnabled, onCheckedChange = { setAppLock(it) })
                                },
                            )
                            GroupRow(
                                title = "Quick Settings tile",
                                value = tileHint ?: if (settings.tileAdded) "Added" else null,
                                showChevron = !settings.tileAdded,
                                divider = false,
                                onClick = {
                                    tileHint = null
                                    requestAddSaveClipboardTile(context) { outcome ->
                                        when (outcome) {
                                            TileAddOutcome.ADDED,
                                            TileAddOutcome.ALREADY_ADDED,
                                            -> {
                                                settingsStore.setTileAdded(true)
                                                performYankHaptic(view, YankHaptic.CONFIRM)
                                            }
                                            TileAddOutcome.NOT_ADDED -> Unit
                                            TileAddOutcome.MANUAL_HINT -> {
                                                tileHint = "Edit Quick Settings and drag Save clipboard into your tiles."
                                            }
                                        }
                                    }
                                },
                            )
                        }
                        appLockProblem?.let { problem ->
                            Text(
                                text = problem.message,
                                fontSize = YankType.meta,
                                color = colors.bad,
                                modifier = Modifier.padding(horizontal = YankSpace.s5, vertical = YankSpace.s2),
                            )
                            if (problem.offersSecuritySettings) {
                                YankSecondaryButton(
                                    onClick = { context.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS)) },
                                    modifier = Modifier.padding(horizontal = YankSpace.s4),
                                ) {
                                    Text(text = "Open Android Settings", color = colors.text)
                                }
                            }
                        }

                        GroupTitle("Voice")
                        GroupCard {
                            GroupRow(
                                title = "Dictation",
                                value = if (hasMicrophonePermission(context)) "On" else "Needs the microphone",
                                showChevron = true,
                                onClick = onOpenSpeech,
                            )
                            GroupRow(
                                title = "Type on a computer",
                                subtitle = "Speak into this phone. A paired computer types it.",
                                showChevron = true,
                                onClick = onOpenTypeOn,
                            )
                            GroupRow(
                                title = "Meetings",
                                subtitle = "Record, write down and save a meeting. The recording is saved with it.",
                                showChevron = true,
                                divider = !providerConfig.canTranscribe,
                                onClick = onOpenMeetings,
                            )
                            providerConfig.endpoint?.let { endpoint ->
                                GroupRow(
                                    title = "Use my provider for speech",
                                    subtitle = "Dictation, meetings and voice memos go to ${endpoint.host}.",
                                    divider = false,
                                    trailing = {
                                        YankSwitch(
                                            checked = settings.useProviderForSpeech,
                                            onCheckedChange = { settingsStore.setUseProviderForSpeech(it) },
                                        )
                                    },
                                )
                            }
                        }
                    }

                    SettingsPage.HISTORY -> GroupCard {
                        GroupRow(
                            title = "Keep clips for",
                            value = settings.retention.label,
                            showChevron = true,
                            onClick = { showRetentionDialog = true },
                        )
                        GroupRow(
                            title = "Forget passwords and one-time codes",
                            trailing = {
                                YankSwitch(
                                    checked = settings.forgetSensitive,
                                    onCheckedChange = { settingsStore.setForgetSensitive(it) },
                                )
                            },
                        )
                        GroupRow(
                            title = "Clean links when copied",
                            trailing = {
                                YankSwitch(
                                    checked = settings.cleanLinks,
                                    onCheckedChange = {
                                        settingsStore.setCleanLinks(it)
                                        syncEngine.requestBackgroundSync()
                                    },
                                )
                            },
                        )
                        GroupRow(
                            title = "Empty the clipboard in",
                            value = autoClearLabel(settings.autoClearSeconds),
                            showChevron = true,
                            onClick = { showAutoClearDialog = true },
                        )
                        GroupRow(
                            title = "Pause",
                            trailing = {
                                YankSwitch(
                                    checked = settings.capturePaused,
                                    onCheckedChange = { settingsStore.setCapturePaused(it) },
                                )
                            },
                        )
                        GroupRow(
                            title = "Clear history…",
                            titleColor = colors.bad,
                            divider = false,
                            onClick = { showClearDialog = true },
                        )
                    }

                    SettingsPage.DEVICES -> GroupCard {
                        GroupRow(
                            title = "Your devices",
                            value = if (syncState.connected) syncState.devices.size.toString() else null,
                            showChevron = true,
                            onClick = onOpenDevices,
                        )
                        GroupRow(
                            title = "Add device",
                            showChevron = true,
                            divider = false,
                            onClick = onAddDevice,
                        )
                    }

                    SettingsPage.COMMANDS -> {
                        GroupTitle("AI")
                        GroupCard {
                            GroupRow(
                                title = "Your provider",
                                value = providerConfig.endpoint?.host?.takeIf { providerConfig.isReady } ?: "Off",
                                showChevron = true,
                                divider = false,
                                onClick = { showProviderDialog = true },
                            )
                        }

                        GroupTitle("This morning")
                        GroupCard {
                            GroupRow(
                                title = "Daily digest",
                                value = if (settings.digest.enabled) "On" else "Off",
                                showChevron = true,
                                divider = false,
                                onClick = onOpenDigest,
                            )
                        }
                    }
                }
                Spacer(modifier = Modifier.height(YankSpace.s6))
            }
        }

        YankToast(
            visible = toastVisible,
            label = toastLabel,
            nonce = toastNonce,
            isError = toastIsError,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(bottom = TOAST_BOTTOM),
        )
    }

    if (showRetentionDialog) {
        AlertDialog(
            onDismissRequest = { showRetentionDialog = false },
            title = { Text("Keep clips for") },
            text = {
                Column(modifier = Modifier.selectableGroup()) {
                    for (option in RetentionPeriod.entries) {
                        SettingsChoice(
                            label = option.label,
                            selected = settings.retention == option,
                            onClick = { chooseRetention(option) },
                        )
                    }
                }
            },
            confirmButton = {
                YankSecondaryButton(onClick = { showRetentionDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showProviderDialog) ProviderDialog(aiProvider) { showProviderDialog = false }

    if (showAutoClearDialog) {
        AlertDialog(
            onDismissRequest = { showAutoClearDialog = false },
            title = { Text("Empty the clipboard in") },
            text = {
                Column(modifier = Modifier.selectableGroup()) {
                    for ((seconds, label) in AUTO_CLEAR_OPTIONS) {
                        SettingsChoice(
                            label = label,
                            selected = settings.autoClearSeconds == seconds,
                            onClick = {
                                showAutoClearDialog = false
                                settingsStore.setAutoClearSeconds(seconds)
                                syncEngine.requestBackgroundSync()
                                performYankHaptic(view, YankHaptic.TAP)
                            },
                        )
                    }
                }
            },
            confirmButton = {
                YankSecondaryButton(onClick = { showAutoClearDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    val retentionConfirm = pendingRetentionConfirm
    if (retentionConfirm != null) {
        val clipCount = if (retentionConfirm.deletingCount == 1) "1 clip" else "${retentionConfirm.deletingCount} clips"
        AlertDialog(
            onDismissRequest = { pendingRetentionConfirm = null },
            title = { Text("Keep clips for ${retentionConfirm.retention.label}?") },
            text = { Text("$clipCount older than ${retentionConfirm.retention.label} will be deleted. Saved stays.") },
            confirmButton = {
                YankSecondaryButton(
                    onClick = {
                        val chosen = retentionConfirm.retention
                        pendingRetentionConfirm = null
                        scope.launch {
                            try {
                                if (!repository.pruneHistory(chosen)) {
                                    performYankHaptic(view, YankHaptic.REJECT)
                                    showToast("Could not apply the change", isError = true)
                                    return@launch
                                }
                                applyRetention(chosen)
                                performYankHaptic(view, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SETTINGS_TAG, "Unable to prune expired clips: ${error.message}", error)
                                performYankHaptic(view, YankHaptic.REJECT)
                                showToast("Could not apply the change", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Delete clips", color = colors.bad)
                }
            },
            dismissButton = {
                YankSecondaryButton(onClick = { pendingRetentionConfirm = null }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showClearDialog) {
        AlertDialog(
            onDismissRequest = { showClearDialog = false },
            title = { Text("Clear history?") },
            text = {
                Text(
                    if (syncState.connected) {
                        "Every clip, including Saved, is deleted from this phone and from your other devices."
                    } else {
                        "Every clip, including Saved, is deleted from this phone."
                    },
                )
            },
            confirmButton = {
                YankSecondaryButton(
                    onClick = {
                        showClearDialog = false
                        scope.launch {
                            try {
                                pendingDeleteController.clearPendingState()
                                syncEngine.clearHistoryAcrossDevices()
                                performYankHaptic(view, YankHaptic.CONFIRM)
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (error: Exception) {
                                Log.w(SETTINGS_TAG, "Unable to clear history: ${error.message}", error)
                                performYankHaptic(view, YankHaptic.REJECT)
                                showToast("Could not clear history", isError = true)
                            }
                        }
                    },
                ) {
                    Text("Clear history", color = colors.bad)
                }
            },
            dismissButton = {
                YankSecondaryButton(onClick = { showClearDialog = false }) {
                    Text("Cancel")
                }
            },
        )
    }

    if (showAbout) {
        AlertDialog(
            onDismissRequest = { showAbout = false },
            title = { Text("About Yank") },
            text = {
                Column {
                    Text(text = "Version ${BuildConfig.VERSION_NAME}", fontSize = YankType.body, color = colors.text2)
                    AboutLink("Privacy policy") { openExternalLink(PRIVACY_POLICY_URL) }
                    AboutLink("Support") { openExternalLink(SUPPORT_URL) }
                    AboutLink("Report an issue") { openExternalLink(REPORT_ISSUE_URL) }
                }
            },
            confirmButton = {
                YankSecondaryButton(onClick = { showAbout = false }) {
                    Text("Done")
                }
            },
        )
    }
}

@Composable
private fun SettingsChoice(label: String, selected: Boolean, onClick: () -> Unit) {
    val colors = LocalYankColors.current
    YankChoiceRow(selected = selected, onClick = onClick) {
        RadioButton(
            selected = selected,
            onClick = null,
            colors = RadioButtonDefaults.colors(selectedColor = colors.ink, unselectedColor = colors.text2),
        )
        Text(text = label, fontSize = YankType.body, modifier = Modifier.padding(vertical = YankSpace.s3))
    }
}

@Composable
private fun AboutLink(label: String, onClick: () -> Unit) {
    Text(
        text = label,
        fontSize = YankType.body,
        color = LocalYankColors.current.text,
        textDecoration = TextDecoration.Underline,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(vertical = YankSpace.s3),
    )
}

private tailrec fun Context.findFragmentActivity(): FragmentActivity? = when (this) {
    is FragmentActivity -> this
    is ContextWrapper -> baseContext.findFragmentActivity()
    else -> null
}
