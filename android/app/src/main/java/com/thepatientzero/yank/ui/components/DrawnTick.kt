// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.ui.theme.LocalReduceMotion

@Composable
fun DrawnTick(
    color: Color,
    modifier: Modifier = Modifier,
    size: Dp = 18.dp,
    strokeWidth: Dp = 2.dp,
    animationKey: Any = Unit,
) {
    val reduceMotion = LocalReduceMotion.current
    val progress = remember(animationKey) { Animatable(if (reduceMotion) 1f else 0f) }

    LaunchedEffect(animationKey, reduceMotion) {
        if (reduceMotion) {
            progress.snapTo(1f)
        } else {
            progress.snapTo(0f)
            progress.animateTo(
                targetValue = 1f,
                animationSpec = tween(durationMillis = 240, easing = FastOutSlowInEasing),
            )
        }
    }

    Canvas(modifier = modifier.size(size)) {
        val p = progress.value
        val stroke = strokeWidth.toPx()
        val start = Offset(this.size.width * 0.18f, this.size.height * 0.54f)
        val mid = Offset(this.size.width * 0.42f, this.size.height * 0.78f)
        val end = Offset(this.size.width * 0.84f, this.size.height * 0.24f)

        val split = 0.42f
        if (p > 0f) {
            val seg1 = (p / split).coerceIn(0f, 1f)
            drawLine(
                color = color,
                start = start,
                end = Offset(
                    x = start.x + (mid.x - start.x) * seg1,
                    y = start.y + (mid.y - start.y) * seg1,
                ),
                strokeWidth = stroke,
                cap = StrokeCap.Round,
            )
        }
        if (p > split) {
            val seg2 = ((p - split) / (1f - split)).coerceIn(0f, 1f)
            drawLine(
                color = color,
                start = mid,
                end = Offset(
                    x = mid.x + (end.x - mid.x) * seg2,
                    y = mid.y + (end.y - mid.y) * seg2,
                ),
                strokeWidth = stroke,
                cap = StrokeCap.Round,
            )
        }
    }
}
