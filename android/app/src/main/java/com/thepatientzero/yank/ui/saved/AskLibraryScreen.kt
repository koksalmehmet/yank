// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.saved

import android.util.Log
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.thepatientzero.yank.data.AiProvider
import com.thepatientzero.yank.data.AiProviderException
import com.thepatientzero.yank.data.LibraryAi
import com.thepatientzero.yank.data.LibraryText
import com.thepatientzero.yank.data.SavedRecord
import com.thepatientzero.yank.data.SavedRepository
import com.thepatientzero.yank.ui.components.GroupCard
import com.thepatientzero.yank.ui.components.GroupRow
import com.thepatientzero.yank.ui.components.GroupTitle
import com.thepatientzero.yank.ui.components.YankButton
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSwitch
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private const val ASK_TAG = "YankAskLibrary"
private const val MAX_SOURCES = 5

enum class AskScope(val title: String, val kinds: Set<String>, val hint: String) {
    LIBRARY(
        "Ask your library",
        setOf(SavedRecord.KIND_NOTE, SavedRecord.KIND_PAGE, SavedRecord.KIND_MEETING, SavedRecord.KIND_VOICE),
        "Ask about anything you saved. Only the text this phone holds is looked through.",
    ),
    MEETINGS(
        "Ask your meetings",
        setOf(SavedRecord.KIND_MEETING),
        "Ask about what was said and decided in your meetings. Only the meetings this phone holds are looked through.",
    ),
}

@Composable
fun AskLibraryScreen(scope: AskScope, saved: SavedRepository, provider: AiProvider, onOpenSaved: (String) -> Unit, onBack: () -> Unit) {
    val colors = LocalYankColors.current
    val coroutines = rememberCoroutineScope()
    val ai = remember(provider) { LibraryAi(provider) }
    var question by remember { mutableStateOf("") }
    var working by remember { mutableStateOf(false) }
    var found by remember { mutableStateOf<List<LibraryText>?>(null) }
    var chosen by remember { mutableStateOf<Set<String>>(emptySet()) }
    var answer by remember { mutableStateOf<String?>(null) }
    var sent by remember { mutableStateOf<List<LibraryText>>(emptyList()) }
    var problem by remember { mutableStateOf<String?>(null) }

    fun find() {
        working = true
        problem = null
        answer = null
        found = null
        coroutines.launch {
            try {
                val matches = saved.textsFor(question, scope.kinds, MAX_SOURCES)
                if (matches.isEmpty()) {
                    problem = "Nothing saved on this phone mentions that."
                } else {
                    found = matches
                    chosen = matches.map { it.id }.toSet()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                Log.w(ASK_TAG, "Could not read the saved items: ${error.message}")
                problem = "Could not read your saved items."
            } finally {
                working = false
            }
        }
    }

    fun ask() {
        val items = found.orEmpty().filter { it.id in chosen }
        working = true
        problem = null
        coroutines.launch {
            try {
                answer = ai.answerFromItems(items, question.trim())
                sent = items
                found = null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: AiProviderException) {
                problem = error.message
            } catch (error: Exception) {
                Log.w(ASK_TAG, "The provider could not answer: ${error.message}")
                problem = "The provider could not answer."
            } finally {
                working = false
            }
        }
    }

    ScreenFrame(title = scope.title, onBack = onBack) {
        Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).navigationBarsPadding()) {
            Text(scope.hint, fontSize = YankType.meta, color = colors.text2, modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s3))
            Column(modifier = Modifier.padding(horizontal = YankSpace.s4)) {
                YankField(label = "Question", value = question, onValueChange = { question = it }, singleLine = false, enabled = !working)
                YankButton(
                    onClick = ::find,
                    enabled = question.isNotBlank() && !working,
                    modifier = Modifier.fillMaxWidth().padding(top = YankSpace.s3),
                ) { Text(if (working && found == null) "Looking…" else "Find what could answer it") }
            }
            problem?.let { Text(it, fontSize = YankType.meta, color = colors.bad, modifier = Modifier.padding(YankSpace.s4)) }
            found?.let { matches ->
                GroupTitle("Send to your provider")
                GroupCard {
                    matches.forEachIndexed { index, match ->
                        GroupRow(
                            title = match.title,
                            divider = index < matches.lastIndex,
                            trailing = {
                                YankSwitch(
                                    checked = match.id in chosen,
                                    onCheckedChange = { on -> chosen = if (on) chosen + match.id else chosen - match.id },
                                )
                            },
                        )
                    }
                }
                Column(modifier = Modifier.padding(horizontal = YankSpace.s4)) {
                    YankButton(
                        onClick = ::ask,
                        enabled = chosen.isNotEmpty() && !working,
                        modifier = Modifier.fillMaxWidth().padding(top = YankSpace.s3),
                    ) { Text(if (working) "Asking…" else "Ask") }
                }
            }
            answer?.let { text ->
                SelectionContainer {
                    Text(text, fontSize = YankType.body, modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s4))
                }
                GroupTitle("Answered from")
                GroupCard {
                    sent.forEachIndexed { index, source ->
                        GroupRow(title = source.title, divider = index < sent.lastIndex, showChevron = true, onClick = { onOpenSaved(source.id) })
                    }
                }
            }
        }
    }
}
