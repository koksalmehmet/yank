// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.speech

import android.Manifest
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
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
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.thepatientzero.yank.data.SettingsStore
import com.thepatientzero.yank.data.VocabularyEntry
import com.thepatientzero.yank.data.WordReplacement
import com.thepatientzero.yank.data.YankSettings
import com.thepatientzero.yank.ime.typing.LearnedWords
import com.thepatientzero.yank.ime.typing.TypingLanguage
import com.thepatientzero.yank.ime.typing.TypingLanguages
import com.thepatientzero.yank.speech.ModelState
import com.thepatientzero.yank.speech.SpeechEngine
import com.thepatientzero.yank.speech.SpeechModel
import com.thepatientzero.yank.speech.SpeechModelStore
import com.thepatientzero.yank.speech.hasMicrophonePermission
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankSwitch
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import java.util.Locale
import kotlinx.coroutines.launch

private val TOP_BAR_HEIGHT = 56.dp
private val TOP_BAR_SIDE = 48.dp

/**
 * Dictation: the microphone, the speech models, the language, and the words the engine should know. The keyboard cannot ask
 * for the microphone itself, so this screen is where it is allowed.
 */
@Composable
fun SpeechScreen(
    settings: YankSettings,
    settingsStore: SettingsStore,
    models: SpeechModelStore,
    learned: LearnedWords,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val typingLanguages = remember { TypingLanguages(context) }
    var enabledLanguages by remember { mutableStateOf(typingLanguages.enabled()) }
    val scope = rememberCoroutineScope()
    val colors = LocalYankColors.current
    var micAllowed by remember { mutableStateOf(hasMicrophonePermission(context)) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { micAllowed = hasMicrophonePermission(context) }
    val micLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        micAllowed = granted
        if (!granted) openAppSettings(context)
    }
    var showLanguage by remember { mutableStateOf(false) }
    var editingTerm by remember { mutableStateOf<TermEdit?>(null) }
    var editingReplacement by remember { mutableStateOf<ReplacementEdit?>(null) }
    val chosen = models.catalog.byId(settings.speechModel)

    Column(modifier = Modifier.fillMaxSize().background(colors.canvas).statusBarsPadding()) {
        Row(
            modifier = Modifier.fillMaxWidth().height(TOP_BAR_HEIGHT).padding(horizontal = YankSpace.s2),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(modifier = Modifier.width(TOP_BAR_SIDE)) {
                IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "Back") }
            }
            Text(
                text = "Dictation",
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
                modifier = Modifier.weight(1f),
            )
            Spacer(modifier = Modifier.width(TOP_BAR_SIDE))
        }
        Column(modifier = Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
            if (!SpeechEngine.isAvailable) {
                Text(
                    text = "Dictation needs a 64-bit ARM phone. This one cannot run it.",
                    fontSize = YankType.meta,
                    color = colors.bad,
                    modifier = Modifier.padding(YankSpace.s4),
                )
            }
            SpeechModelSetup(models)
            GroupTitle("Microphone")
            GroupCard {
                GroupRow(
                    title = "Allow the microphone",
                    value = if (micAllowed) "Allowed" else "Not allowed",
                    subtitle = if (micAllowed) null else "The keyboard and Type on computer need it. Audio stays on this phone, unless you use your provider for speech.",
                    showChevron = !micAllowed,
                    divider = false,
                    onClick = if (micAllowed) null else { { micLauncher.launch(Manifest.permission.RECORD_AUDIO) } },
                )
            }
            GroupTitle("Speech model")
            GroupCard {
                val speechModels = models.catalog.speechModels
                speechModels.forEachIndexed { index, model ->
                    ModelRow(
                        model = model,
                        models = models,
                        selected = model == chosen,
                        divider = index < speechModels.lastIndex,
                        onSelect = { settingsStore.setSpeechModel(model.id) },
                        onDownload = { scope.launch { models.download(model) } },
                        onDelete = { models.delete(model) },
                    )
                }
            }
            if (chosen.languages.isNotEmpty()) {
                GroupTitle("Language")
                GroupCard {
                    GroupRow(
                        title = "Spoken language",
                        value = languageLabel(settings.speechLanguage),
                        showChevron = true,
                        divider = false,
                        onClick = { showLanguage = true },
                    )
                }
            }
            GroupTitle("Meetings")
            GroupCard {
                ModelRow(
                    model = models.catalog.speaker,
                    models = models,
                    selected = false,
                    showRadio = false,
                    divider = false,
                    onSelect = {},
                    onDownload = { scope.launch { models.download(models.catalog.speaker) } },
                    onDelete = { models.delete(models.catalog.speaker) },
                )
            }
            GroupTitle("Words the engine should know")
            GroupCard {
                settings.vocabulary.forEach { entry ->
                    GroupRow(
                        title = entry.term,
                        value = entry.soundsLike.joinToString(", ").ifEmpty { null },
                        showChevron = true,
                        onClick = { editingTerm = TermEdit(entry) },
                    )
                }
                GroupRow(title = "Add a word", showChevron = true, divider = false, onClick = { editingTerm = TermEdit(null) })
            }
            GroupTitle("Swap words")
            GroupCard {
                settings.replacements.forEach { replacement ->
                    GroupRow(
                        title = replacement.from,
                        value = replacement.to,
                        showChevron = true,
                        onClick = { editingReplacement = ReplacementEdit(replacement) },
                    )
                }
                GroupRow(title = "Add a swap", showChevron = true, divider = false, onClick = { editingReplacement = ReplacementEdit(null) })
            }
            GroupTitle("Typing keyboard languages")
            GroupCard {
                for ((index, language) in TypingLanguage.entries.withIndex()) {
                    val on = language in enabledLanguages
                    GroupRow(
                        title = language.label,
                        subtitle = if (on && enabledLanguages.size == 1) "At least one language stays on." else null,
                        divider = index < TypingLanguage.entries.lastIndex,
                        onClick = {
                            typingLanguages.setEnabled(language, !on)
                            enabledLanguages = typingLanguages.enabled()
                        },
                        trailing = {
                            YankSwitch(checked = on, onCheckedChange = {
                                typingLanguages.setEnabled(language, it)
                                enabledLanguages = typingLanguages.enabled()
                            })
                        },
                    )
                }
            }
            GroupTitle("Typing keyboard")
            GroupCard {
                GroupRow(
                    title = "Forget the words it learned",
                    subtitle = "Words the Yank keyboard picked up from your typing. They stay on this phone.",
                    divider = false,
                    onClick = { learned.clear() },
                )
            }
            Spacer(modifier = Modifier.height(YankSpace.s6))
        }
    }

    if (showLanguage) {
        LanguageDialog(
            options = chosen.languages,
            current = settings.speechLanguage,
            onDismiss = { showLanguage = false },
            onChoose = {
                showLanguage = false
                settingsStore.setSpeechLanguage(it)
            },
        )
    }
    editingTerm?.let { edit ->
        TermDialog(
            edit = edit,
            onDismiss = { editingTerm = null },
            onSave = { entry ->
                editingTerm = null
                val rest = settings.vocabulary.filter { it != edit.original }
                settingsStore.setVocabulary(rest + entry)
            },
            onDelete = {
                editingTerm = null
                settingsStore.setVocabulary(settings.vocabulary.filter { it != edit.original })
            },
        )
    }
    editingReplacement?.let { edit ->
        ReplacementDialog(
            edit = edit,
            onDismiss = { editingReplacement = null },
            onSave = { replacement ->
                editingReplacement = null
                settingsStore.setReplacements(settings.replacements.filter { it != edit.original } + replacement)
            },
            onDelete = {
                editingReplacement = null
                settingsStore.setReplacements(settings.replacements.filter { it != edit.original })
            },
        )
    }
}

private data class TermEdit(val original: VocabularyEntry?)

private data class ReplacementEdit(val original: WordReplacement?)

private fun openAppSettings(context: Context) {
    context.startActivity(
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
    )
}

private fun languageLabel(code: String): String =
    if (code == YankSettings.SPEECH_LANGUAGE_AUTO) "Detect it" else Locale.forLanguageTag(code).getDisplayLanguage(Locale.getDefault())
        .replaceFirstChar { it.uppercase() }

@Composable
private fun ModelRow(
    model: SpeechModel,
    models: SpeechModelStore,
    selected: Boolean,
    divider: Boolean,
    onSelect: () -> Unit,
    onDownload: () -> Unit,
    onDelete: () -> Unit,
    showRadio: Boolean = true,
) {
    val state by models.state(model).collectAsState()
    val ready = state is ModelState.Ready
    var confirmDelete by remember { mutableStateOf(false) }
    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text("Delete “${model.label}”?") },
            text = { Text("It frees ${model.megabytes} MB. You can download it again.") },
            confirmButton = { YankSecondaryButton(onClick = { confirmDelete = false; onDelete() }) { Text("Delete") } },
            dismissButton = { YankSecondaryButton(onClick = { confirmDelete = false }) { Text("Cancel") } },
        )
    }
    GroupRow(
        title = model.label,
        subtitle = when (val current = state) {
            is ModelState.Failed -> current.message
            else -> "${model.note} ${model.megabytes} MB."
        },
        subtitleIsProblem = state is ModelState.Failed,
        value = when (val current = state) {
            ModelState.Available -> "Download"
            ModelState.Ready -> if (selected) "In use" else "On this phone"
            is ModelState.Loading -> "${current.percent}%"
            is ModelState.Failed -> "Try again"
        },
        divider = divider,
        onClick = {
            when {
                state is ModelState.Loading -> Unit
                !ready -> onDownload()
                showRadio && !selected -> onSelect()
                else -> confirmDelete = true
            }
        },
        trailing = if (showRadio && ready) { { RadioButton(selected = selected, onClick = onSelect) } } else null,
    )
}

@Composable
private fun LanguageDialog(options: List<String>, current: String, onDismiss: () -> Unit, onChoose: (String) -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Spoken language") },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
                (listOf(YankSettings.SPEECH_LANGUAGE_AUTO) + options).forEach { code ->
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
                        RadioButton(selected = code == current, onClick = { onChoose(code) })
                        Text(languageLabel(code), fontSize = YankType.body)
                    }
                }
            }
        },
        confirmButton = { YankSecondaryButton(onClick = onDismiss) { Text("Close") } },
    )
}

@Composable
private fun TermDialog(edit: TermEdit, onDismiss: () -> Unit, onSave: (VocabularyEntry) -> Unit, onDelete: () -> Unit) {
    var term by remember { mutableStateOf(edit.original?.term.orEmpty()) }
    var spellings by remember { mutableStateOf(edit.original?.soundsLike.orEmpty().joinToString(", ")) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (edit.original == null) "Add a word" else "Change a word") },
        text = {
            Column {
                YankField(label = "Word or name", value = term, onValueChange = { term = it })
                Spacer(modifier = Modifier.height(YankSpace.s3))
                YankField(
                    label = "Often written wrongly as (optional, separated by commas)",
                    value = spellings,
                    onValueChange = { spellings = it },
                )
            }
        },
        confirmButton = {
            YankSecondaryButton(
                enabled = term.isNotBlank(),
                onClick = {
                    onSave(VocabularyEntry(term.trim(), spellings.split(',').map { it.trim() }.filter { it.length >= MIN_SPELLING }))
                },
            ) { Text("Save") }
        },
        dismissButton = {
            Row {
                if (edit.original != null) YankSecondaryButton(onClick = onDelete) { Text("Delete") }
                YankSecondaryButton(onClick = onDismiss) { Text("Cancel") }
            }
        },
    )
}

@Composable
private fun ReplacementDialog(edit: ReplacementEdit, onDismiss: () -> Unit, onSave: (WordReplacement) -> Unit, onDelete: () -> Unit) {
    var from by remember { mutableStateOf(edit.original?.from.orEmpty()) }
    var to by remember { mutableStateOf(edit.original?.to.orEmpty()) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (edit.original == null) "Add a swap" else "Change a swap") },
        text = {
            Column {
                YankField(label = "When I say", value = from, onValueChange = { from = it })
                Spacer(modifier = Modifier.height(YankSpace.s3))
                YankField(label = "Write", value = to, onValueChange = { to = it })
            }
        },
        confirmButton = {
            YankSecondaryButton(enabled = from.isNotBlank(), onClick = { onSave(WordReplacement(from.trim(), to.trim())) }) { Text("Save") }
        },
        dismissButton = {
            Row {
                if (edit.original != null) YankSecondaryButton(onClick = onDelete) { Text("Delete") }
                YankSecondaryButton(onClick = onDismiss) { Text("Cancel") }
            }
        },
    )
}

/** The engine ignores a spelling shorter than two letters, so the list keeps only longer ones. */
private const val MIN_SPELLING = 2
