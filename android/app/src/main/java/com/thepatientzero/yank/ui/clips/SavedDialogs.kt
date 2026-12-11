package com.thepatientzero.yank.ui.clips

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardCapitalization
import com.thepatientzero.yank.ui.components.YankField
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

/** The form behind "Save…": a name and an optional keyword. [problem] is what the person must fix. */
@Composable
internal fun SaveClipDialog(
    initialName: String,
    problem: String?,
    onDismiss: () -> Unit,
    onSave: (name: String, keyword: String) -> Unit,
) {
    val colors = LocalYankColors.current
    var name by remember(initialName) { mutableStateOf(initialName) }
    var keyword by remember(initialName) { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Save clip") },
        text = {
            Column {
                YankField(
                    label = "Name",
                    value = name,
                    onValueChange = { name = it },
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
                )
                Spacer(modifier = Modifier.height(YankSpace.s3))
                YankField(
                    label = "Keyword",
                    value = keyword,
                    onValueChange = { keyword = it },
                    placeholder = ";addr",
                )
                if (problem != null) {
                    Spacer(modifier = Modifier.height(YankSpace.s2))
                    Text(text = problem, fontSize = YankType.meta, color = colors.bad)
                }
            }
        },
        confirmButton = {
            YankSecondaryButton(onClick = { onSave(name, keyword) }) {
                Text("Save")
            }
        },
        dismissButton = {
            YankSecondaryButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

/** Asks before an item leaves Saved. */
@Composable
internal fun RemoveSavedDialog(
    title: String,
    onDismiss: () -> Unit,
    onRemove: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Remove “$title” from Saved?") },
        confirmButton = {
            YankSecondaryButton(onClick = onRemove) {
                Text("Remove")
            }
        },
        dismissButton = {
            YankSecondaryButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}
