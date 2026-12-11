// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius

private val KeyShape = RoundedCornerShape(YankRadius.inset)

@Composable
fun YankKeyCap(
    modifier: Modifier = Modifier,
    selected: Boolean = false,
    content: @Composable () -> Unit,
) {
    val colors = LocalYankColors.current
    Surface(
        modifier = modifier.dropShadow(
            shape = KeyShape,
            shadow = Shadow(radius = 0.dp, color = colors.keyShadow, offset = DpOffset(0.dp, 1.dp)),
        ),
        shape = KeyShape,
        color = if (selected) colors.highlight else colors.card,
        contentColor = if (selected) colors.ink else colors.text,
        content = content,
    )
}
