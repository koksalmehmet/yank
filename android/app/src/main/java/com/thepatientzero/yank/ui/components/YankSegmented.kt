// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankType

private val SEGMENT_HEIGHT = 40.dp

/** Recent | Saved: a pill with a 1 dp outline, amber wash on the selected side, no check mark. */
@Composable
fun YankSegmented(
    options: List<String>,
    selectedIndex: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    val buttonColors = SegmentedButtonDefaults.colors(
        activeContainerColor = colors.accentSoft,
        activeContentColor = MaterialTheme.colorScheme.onSurface,
        activeBorderColor = colors.segmentBorder,
        inactiveContainerColor = Color.Transparent,
        inactiveContentColor = MaterialTheme.colorScheme.onSurface,
        inactiveBorderColor = colors.segmentBorder,
    )
    SingleChoiceSegmentedButtonRow(modifier = modifier.fillMaxWidth()) {
        options.forEachIndexed { index, label ->
            SegmentedButton(
                selected = index == selectedIndex,
                onClick = { onSelect(index) },
                shape = SegmentedButtonDefaults.itemShape(index, options.size),
                colors = buttonColors,
                icon = {},
                modifier = Modifier.height(SEGMENT_HEIGHT),
            ) {
                Text(text = label, fontSize = YankType.meta)
            }
        }
    }
}
