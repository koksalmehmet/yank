// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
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
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankMotion
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankTypeScale

@Composable
fun CopiedCapsule(
    visible: Boolean,
    label: String,
    nonce: Int,
    modifier: Modifier = Modifier,
    isError: Boolean = false,
) {
    val reduceMotion = LocalReduceMotion.current
    val yankColors = LocalYankColors.current

    val enter = if (reduceMotion) {
        EnterTransition.None
    } else {
        fadeIn(tween(YankMotion.QUICK_MS)) + scaleIn(
            initialScale = 0.88f,
            animationSpec = spring(
                dampingRatio = Spring.DampingRatioMediumBouncy,
                stiffness = Spring.StiffnessMediumLow,
            ),
        )
    }
    val exit = if (reduceMotion) {
        ExitTransition.None
    } else {
        fadeOut(tween(YankMotion.STATE_MS)) + scaleOut(
            targetScale = 0.94f,
            animationSpec = tween(YankMotion.STATE_MS),
        )
    }

    val containerColor = if (isError) yankColors.danger else MaterialTheme.colorScheme.inverseSurface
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
            border = BorderStroke(YankHairline.width, yankColors.hairline.copy(alpha = 0.4f)),
            shadowElevation = 4.dp,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        ) {
            Row(
                modifier = Modifier
                    .heightIn(min = 36.dp)
                    .padding(horizontal = YankSpace.xl, vertical = YankSpace.sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(YankSpace.sm),
            ) {
                if (!isError) {
                    DrawnTick(
                        color = contentColor,
                        size = 16.dp,
                        strokeWidth = 2.dp,
                        animationKey = nonce,
                    )
                }
                Text(
                    text = label,
                    fontSize = YankTypeScale.input,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }
    }
}
