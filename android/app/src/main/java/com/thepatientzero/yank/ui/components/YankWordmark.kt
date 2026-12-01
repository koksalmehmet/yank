// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.sp
import com.thepatientzero.yank.ui.theme.LocalReduceMotion
import com.thepatientzero.yank.ui.theme.LocalYankColors

@Composable
fun YankWordmark(
    modifier: Modifier = Modifier,
    fontSize: TextUnit = 32.sp,
    pulseKey: Any? = null,
) {
    val yankColors = LocalYankColors.current
    val reduceMotion = LocalReduceMotion.current
    val dotScale = remember { Animatable(1f) }

    LaunchedEffect(pulseKey) {
        if (pulseKey != null && !reduceMotion) {
            dotScale.snapTo(1.38f)
            dotScale.animateTo(
                targetValue = 1f,
                animationSpec = spring(
                    dampingRatio = Spring.DampingRatioMediumBouncy,
                    stiffness = Spring.StiffnessMedium,
                ),
            )
        }
    }

    val dotColor = if (yankColors.accentFill == Color(0xFFFBBF24)) {
        Color(0xFFE0A100)
    } else {
        yankColors.accentFill
    }

    Row(
        modifier = modifier,
        verticalAlignment = Alignment.Bottom,
    ) {
        Text(
            text = "Yank",
            fontFamily = FontFamily.Serif,
            fontWeight = FontWeight.SemiBold,
            fontSize = fontSize,
            lineHeight = fontSize * 1.15f,
            color = MaterialTheme.colorScheme.onSurface,
        )
        Text(
            text = ".",
            fontFamily = FontFamily.Serif,
            fontWeight = FontWeight.SemiBold,
            fontSize = fontSize,
            lineHeight = fontSize * 1.15f,
            color = dotColor,
            modifier = Modifier.graphicsLayer {
                scaleX = dotScale.value
                scaleY = dotScale.value
            },
        )
    }
}
