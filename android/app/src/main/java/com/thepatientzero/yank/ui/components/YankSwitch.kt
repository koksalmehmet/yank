// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.yankPillFocus

@Composable
fun YankSwitch(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = LocalYankColors.current
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    Switch(
        checked = checked,
        onCheckedChange = onCheckedChange,
        modifier = modifier.yankPillFocus(focused, colors.highlight),
        interactionSource = source,
        colors = SwitchDefaults.colors(
            checkedThumbColor = colors.checkedThumb,
            checkedTrackColor = colors.checkedTrack,
            checkedBorderColor = colors.checkedTrack,
            uncheckedThumbColor = colors.card,
            uncheckedTrackColor = colors.fill,
            uncheckedBorderColor = colors.controlBorder,
        ),
    )
}
