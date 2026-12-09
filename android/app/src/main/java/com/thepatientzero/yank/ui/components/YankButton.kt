// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LocalMinimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.yankPillFocus

private val ActionPadding = PaddingValues(horizontal = 20.dp, vertical = 10.dp)

enum class YankButtonStyle { Primary, Highlight, Secondary }

@Composable
fun YankButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    style: YankButtonStyle = YankButtonStyle.Primary,
    content: @Composable RowScope.() -> Unit,
) {
    val colors = LocalYankColors.current
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    val container = when (style) {
        YankButtonStyle.Primary -> colors.text
        YankButtonStyle.Highlight -> colors.highlight
        YankButtonStyle.Secondary -> colors.card
    }
    val label = when (style) {
        YankButtonStyle.Primary -> colors.canvas
        YankButtonStyle.Highlight -> colors.ink
        YankButtonStyle.Secondary -> colors.text
    }
    CompositionLocalProvider(LocalMinimumInteractiveComponentSize provides YankControlTarget.button) {
        Button(
            onClick = onClick,
            modifier = modifier
                .heightIn(min = YankControlTarget.button)
                .yankPillFocus(focused, colors.highlight),
            enabled = enabled,
            shape = CircleShape,
            colors = ButtonDefaults.buttonColors(containerColor = container, contentColor = label),
            border = if (style == YankButtonStyle.Secondary) BorderStroke(YankHairline.width, colors.controlBorder) else null,
            interactionSource = source,
            contentPadding = ActionPadding,
            content = content,
        )
    }
}

@Composable
fun YankSecondaryButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    content: @Composable RowScope.() -> Unit,
) = YankButton(
    onClick = onClick,
    modifier = modifier,
    enabled = enabled,
    style = YankButtonStyle.Secondary,
    content = content,
)
