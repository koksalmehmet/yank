// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.yankPillFocus

private val SEGMENT_HEIGHT = 36.dp
private val SEGMENT_GAP = 6.dp

@Composable
fun YankSegmented(
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    Row(
        modifier = modifier
            .fillMaxWidth()
            .selectableGroup()
            .background(colors.groundWash, CircleShape)
            .padding(YankSpace.s1),
        horizontalArrangement = Arrangement.spacedBy(SEGMENT_GAP),
    ) {
        options.forEachIndexed { index, label ->
            val selected = index == selectedIndex
            val source = remember { MutableInteractionSource() }
            val focused by source.collectIsFocusedAsState()
            val textColor = if (selected) colors.ink else colors.onGround
            Box(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = SEGMENT_HEIGHT)
                    .yankPillFocus(focused, colors.highlight)
                    .clip(CircleShape)
                    .background(if (selected) colors.highlight else Color.Transparent)
                    .selectable(
                        selected = selected,
                        interactionSource = source,
                        indication = ripple(color = textColor),
                        role = Role.RadioButton,
                        onClick = { onSelect(index) },
                    )
                    .padding(horizontal = YankSpace.s1),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    color = textColor,
                    style = MaterialTheme.typography.labelLarge,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
