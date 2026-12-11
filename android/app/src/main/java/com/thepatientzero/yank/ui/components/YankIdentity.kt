// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.R
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankControlTarget
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.yankPillFocus

private val SMALL_TILE = 36.dp
private val LARGE_MARK = 28.dp
private val SMALL_MARK = 22.dp
private val GROUND_ICON = 18.dp

@Composable
fun YankAppTile(small: Boolean = false) {
    val colors = LocalYankColors.current
    Box(
        modifier = Modifier
            .size(if (small) SMALL_TILE else YankControlTarget.button)
            .background(
                colors.highlight,
                RoundedCornerShape(if (small) YankRadius.smallTile else YankRadius.field),
            ),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            painter = painterResource(R.drawable.ic_tile_yank),
            contentDescription = null,
            tint = colors.ground,
            modifier = Modifier.size(if (small) SMALL_MARK else LARGE_MARK),
        )
    }
}

@Composable
fun YankGroundIconButton(
    icon: ImageVector,
    description: String,
    onClick: () -> Unit,
    small: Boolean = false,
) {
    val colors = LocalYankColors.current
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    IconButton(
        onClick = onClick,
        modifier = Modifier
            .size(if (small) SMALL_TILE else YankControlTarget.button)
            .yankPillFocus(focused, colors.highlight),
        shape = CircleShape,
        interactionSource = source,
        colors = IconButtonDefaults.iconButtonColors(
            containerColor = colors.groundWash,
            contentColor = colors.onGround,
        ),
    ) {
        Icon(icon, contentDescription = description, modifier = Modifier.size(GROUND_ICON))
    }
}

@Composable
fun YankKeyboardBar(modifier: Modifier = Modifier, content: @Composable RowScope.() -> Unit) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = YankControlTarget.keyboardBar)
            .background(LocalYankColors.current.ground, RoundedCornerShape(YankRadius.keyboardBar))
            .padding(horizontal = YankSpace.s2, vertical = YankSpace.s1),
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        content()
    }
}
