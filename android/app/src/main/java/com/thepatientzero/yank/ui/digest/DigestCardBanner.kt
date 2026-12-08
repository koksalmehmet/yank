// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.digest

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import com.thepatientzero.yank.digest.DigestCard
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

private const val MAX_LINES = 3

/** The morning card at the top of the clip list: what finished overnight, open meeting to-dos and what was saved. */
@Composable
fun DigestCardBanner(card: DigestCard, onOpen: () -> Unit, onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    val colors = LocalYankColors.current
    val lines = buildList {
        addAll(card.overnight)
        if (card.todos.isNotEmpty()) add(if (card.todos.size == 1) "1 to-do from your meetings" else "${card.todos.size} to-dos from your meetings")
        if (card.recent.isNotEmpty()) add(if (card.recent.size == 1) "1 new save in the last day" else "${card.recent.size} new saves in the last day")
    }.take(MAX_LINES)
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4)
            .padding(top = YankSpace.s3)
            .clip(RoundedCornerShape(YankRadius.group))
            .background(colors.group)
            .clickable(onClick = onOpen)
            .padding(start = YankSpace.s4),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(
            modifier = Modifier.weight(1f).padding(vertical = YankSpace.s3),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s1),
        ) {
            Text(text = "This morning", fontSize = YankType.meta, fontWeight = FontWeight.SemiBold, color = colors.text2)
            for (line in lines) {
                Text(text = line, fontSize = YankType.body, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, contentDescription = "Close the daily digest card") }
    }
}
