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
import com.thepatientzero.yank.digest.DigestRow
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import com.thepatientzero.yank.ui.theme.yankCardShadow

private const val MAX_LINES = 3

/** The morning card at the top of the clip list: agent runs that finished, meetings with open to-dos and what was saved. */
@Composable
fun DigestCardBanner(card: DigestCard, onOpen: () -> Unit, onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    val colors = LocalYankColors.current
    val lines = buildList {
        addAll(card.runs)
        addAll(card.meetings)
        addAll(card.back.map { DigestRow(it.name, it.meta) })
        if (card.recent.isNotEmpty()) add(DigestRow(if (card.recent.size == 1) "1 new save in the last day" else "${card.recent.size} new saves in the last day", ""))
    }.take(MAX_LINES)
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = YankSpace.s4)
            .padding(top = YankSpace.s3)
            .yankCardShadow()
            .clip(RoundedCornerShape(YankRadius.card))
            .background(colors.card)
            .clickable(onClick = onOpen)
            .padding(start = YankSpace.s4),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(
            modifier = Modifier.weight(1f).padding(vertical = YankSpace.s3),
            verticalArrangement = Arrangement.spacedBy(YankSpace.s1),
        ) {
            Text(text = "This morning", fontSize = YankType.meta, fontWeight = FontWeight.Bold, color = colors.text2)
            for (line in lines) {
                Row(horizontalArrangement = Arrangement.spacedBy(YankSpace.s3)) {
                    Text(text = line.title, fontSize = YankType.body, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                    if (line.meta.isNotEmpty()) Text(text = line.meta, fontSize = YankType.meta, color = colors.text2, maxLines = 1)
                }
            }
        }
        IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, contentDescription = "Close the daily digest card") }
    }
}
