// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType

private val TOAST_HEIGHT = 44.dp
private val TOAST_PADDING = 18.dp
private val TOAST_TICK = 18.dp
private val TOAST_TICK_STROKE = 2.dp
private val TOAST_SHADOW = 6.dp

/** The dark pill from the boards ("Copied", "Device added"). Fades; Reduce Motion shows it without animation. */
@Composable
fun YankToast(
    visible: Boolean,
    label: String,
    nonce: Int,
    modifier: Modifier = Modifier,
    isError: Boolean = false,
) {
    val reduceMotion = LocalReduceMotion.current
    val colors = LocalYankColors.current

    val enter = if (reduceMotion) EnterTransition.None else fadeIn(tween(YankMotion.QUICK_MS))
    val exit = if (reduceMotion) ExitTransition.None else fadeOut(tween(YankMotion.STATE_MS))

    val containerColor = if (isError) colors.bad else MaterialTheme.colorScheme.inverseSurface
    val contentColor = if (isError) MaterialTheme.colorScheme.onError else MaterialTheme.colorScheme.inverseOnSurface

    AnimatedVisibility(
        visible = visible,
        enter = enter,
        exit = exit,
        modifier = modifier,
    ) {
        Surface(
            shape = CircleShape,
            color = containerColor,
            contentColor = contentColor,
            shadowElevation = TOAST_SHADOW,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        ) {
            Row(
                modifier = Modifier
                    .height(TOAST_HEIGHT)
                    .padding(horizontal = TOAST_PADDING),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(YankSpace.s2),
            ) {
                if (!isError) {
                    DrawnTick(
                        color = contentColor,
                        size = TOAST_TICK,
                        strokeWidth = TOAST_TICK_STROKE,
                        animationKey = nonce,
                    )
                }
                Text(
                    text = label,
                    fontSize = YankType.body,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
    }
}
