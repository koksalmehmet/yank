// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.theme

import android.content.Context
import android.os.Build
import android.provider.Settings
import android.util.Log
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.thepatientzero.yank.data.YankAccent

object YankSpace {
    val xxs = 2.dp
    val hair = 3.dp
    val xs = 4.dp
    val sm = 6.dp
    val md = 8.dp
    val lg = 12.dp
    val xl = 16.dp
    val xxl = 20.dp
    val xxxl = 24.dp
}

object YankRadius {
    val xs = 4.dp
    val sm = 6.dp
    val md = 9.dp
    val lg = 13.dp
    val window = 18.dp
    val launcherWindow = 24.dp
}

object YankTypeScale {
    val micro = 10.sp
    val caption = 11.sp
    val control = 12.sp
    val body = 13.sp
    val input = 14.sp
    val title = 16.sp
    val stat = 20.sp
    val display = 24.sp
}

object YankControlTarget {
    val compact = 24.dp
    val touch = 48.dp
}

object YankHairline {
    val width = 0.5.dp
}

object YankMotion {
    const val INSTANT_MS = 100
    const val QUICK_MS = 140
    const val STATE_MS = 200
    const val PRESENT_MS = 240
    const val NAVIGATION_MS = 280
}

@Immutable
data class YankExtendedColors(
    val accentFill: Color,
    val accentForeground: Color,
    val onAccentFill: Color,
    val hairline: Color,
    val secondaryInk: Color,
    val danger: Color,
    val success: Color,
    val pinSwipeFill: Color,
    val surfaceRaised: Color,
)

val LocalYankColors = staticCompositionLocalOf {
    YankExtendedColors(
        accentFill = Color(0xFFFBBF24),
        accentForeground = Color(0xFF826312),
        onAccentFill = Color(0xFF1A1916),
        hairline = Color(0xFFE7E0D5),
        secondaryInk = Color(0xFF6E665A),
        danger = Color(0xFFC2371F),
        success = Color(0xFF25704A),
        pinSwipeFill = Color(0xFF8A6400),
        surfaceRaised = Color(0xFFFCF9F4),
    )
}

val LocalReduceMotion = staticCompositionLocalOf { false }
val LocalHapticsEnabled = staticCompositionLocalOf { true }

fun isReduceMotionEnabled(context: Context): Boolean {
    return try {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    } catch (error: Exception) {
        Log.w(THEME_TAG, "Unable to read animation scale setting: ${error.message}")
        false
    }
}

private const val THEME_TAG = "YankTheme"
private const val SELECTION_FILL_ALPHA = 0.22f

fun performYankHaptic(view: View, enabled: Boolean, kind: YankHaptic) {
    if (!enabled) return
    val constant = when (kind) {
        YankHaptic.TAP -> HapticFeedbackConstants.CLOCK_TICK
        YankHaptic.CONFIRM -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            HapticFeedbackConstants.CONFIRM
        } else {
            HapticFeedbackConstants.VIRTUAL_KEY
        }
        YankHaptic.LONG_PRESS -> HapticFeedbackConstants.LONG_PRESS
        YankHaptic.REJECT -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            HapticFeedbackConstants.REJECT
        } else {
            HapticFeedbackConstants.LONG_PRESS
        }
    }
    view.performHapticFeedback(constant)
}

enum class YankHaptic { TAP, CONFIRM, LONG_PRESS, REJECT }

private fun yankLightScheme(accent: YankAccent): ColorScheme {
    val primary = Color(accent.lightForegroundRgb)
    val container = Color(accent.fillRgb).copy(alpha = SELECTION_FILL_ALPHA)
    return lightColorScheme(
        primary = primary,
        onPrimary = Color.White,
        primaryContainer = container,
        onPrimaryContainer = Color(0xFF1A1916),
        secondary = Color(0xFF6E665A),
        onSecondary = Color.White,
        secondaryContainer = Color(0xFFEDE7DC),
        onSecondaryContainer = Color(0xFF1A1916),
        background = Color(0xFFF6F2EC),
        onBackground = Color(0xFF1A1916),
        surface = Color(0xFFF6F2EC),
        onSurface = Color(0xFF1A1916),
        surfaceVariant = Color(0xFFEDE7DC),
        onSurfaceVariant = Color(0xFF6E665A),
        surfaceContainerLowest = Color(0xFFFFFFFF),
        surfaceContainerLow = Color(0xFFFCF9F4),
        surfaceContainer = Color(0xFFF2ECE2),
        surfaceContainerHigh = Color(0xFFEBE4D8),
        surfaceContainerHighest = Color(0xFFE4DCCE),
        outline = Color(0xFF8A8175),
        outlineVariant = Color(0xFFE7E0D5),
        error = Color(0xFFC2371F),
        onError = Color.White,
    )
}

private fun yankDarkScheme(accent: YankAccent): ColorScheme {
    val primary = Color(accent.darkForegroundRgb)
    val container = Color(accent.fillRgb).copy(alpha = SELECTION_FILL_ALPHA)
    return darkColorScheme(
        primary = primary,
        onPrimary = Color(0xFF1A1916),
        primaryContainer = container,
        onPrimaryContainer = Color(0xFFF6F2EC),
        secondary = Color(0xFF9C948A),
        onSecondary = Color(0xFF1A1916),
        secondaryContainer = Color(0xFF2D2B27),
        onSecondaryContainer = Color(0xFFF6F2EC),
        background = Color(0xFF1A1916),
        onBackground = Color(0xFFF6F2EC),
        surface = Color(0xFF1A1916),
        onSurface = Color(0xFFF6F2EC),
        surfaceVariant = Color(0xFF232220),
        onSurfaceVariant = Color(0xFF9C948A),
        surfaceContainerLowest = Color(0xFF141311),
        surfaceContainerLow = Color(0xFF232220),
        surfaceContainer = Color(0xFF262421),
        surfaceContainerHigh = Color(0xFF2B2926),
        surfaceContainerHighest = Color(0xFF34312D),
        outline = Color(0xFF6E665A),
        outlineVariant = Color(0xFF33302B),
        error = Color(0xFFFF6B5A),
        onError = Color(0xFF1A1916),
    )
}

private val YankShapes = Shapes(
    extraSmall = RoundedCornerShape(YankRadius.xs),
    small = RoundedCornerShape(YankRadius.sm),
    medium = RoundedCornerShape(YankRadius.md),
    large = RoundedCornerShape(YankRadius.lg),
    extraLarge = RoundedCornerShape(YankRadius.window),
)

private val YankTypography = Typography(
    displaySmall = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.display,
        lineHeight = 30.sp,
    ),
    headlineLarge = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.display,
        lineHeight = 30.sp,
    ),
    headlineMedium = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.stat,
        lineHeight = 26.sp,
    ),
    titleLarge = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.stat,
        lineHeight = 26.sp,
    ),
    titleMedium = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.title,
        lineHeight = 22.sp,
    ),
    titleSmall = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.input,
        lineHeight = 20.sp,
    ),
    bodyLarge = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.Normal,
        fontSize = YankTypeScale.title,
        lineHeight = 22.sp,
    ),
    bodyMedium = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.Normal,
        fontSize = YankTypeScale.input,
        lineHeight = 20.sp,
    ),
    bodySmall = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.Normal,
        fontSize = YankTypeScale.body,
        lineHeight = 18.sp,
    ),
    labelLarge = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.input,
        lineHeight = 18.sp,
    ),
    labelMedium = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.control,
        lineHeight = 16.sp,
    ),
    labelSmall = TextStyle(
        fontFamily = FontFamily.SansSerif,
        fontWeight = FontWeight.SemiBold,
        fontSize = YankTypeScale.caption,
        lineHeight = 14.sp,
    ),
)

@Composable
fun YankTheme(
    accent: YankAccent = YankAccent.AMBER,
    useDynamicColor: Boolean = true,
    hapticsEnabled: Boolean = true,
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    var reduceMotion by remember(context) { mutableStateOf(isReduceMotionEnabled(context)) }

    DisposableEffect(lifecycleOwner, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                reduceMotion = isReduceMotionEnabled(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val isDynamic = useDynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    val colorScheme = when {
        isDynamic -> {
            if (darkTheme) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        }
        darkTheme -> yankDarkScheme(accent)
        else -> yankLightScheme(accent)
    }

    val extended = remember(accent, darkTheme, isDynamic, colorScheme) {
        if (isDynamic) {
            YankExtendedColors(
                accentFill = colorScheme.primary,
                accentForeground = colorScheme.primary,
                onAccentFill = colorScheme.onPrimary,
                hairline = colorScheme.outlineVariant,
                secondaryInk = colorScheme.onSurfaceVariant,
                danger = Color(if (darkTheme) 0xFFFF6B5A else 0xFFC2371F),
                success = Color(if (darkTheme) 0xFF48BB78 else 0xFF25704A),
                pinSwipeFill = Color(0xFF8A6400),
                surfaceRaised = colorScheme.surfaceContainerLow,
            )
        } else {
            YankExtendedColors(
                accentFill = Color(accent.fillRgb),
                accentForeground = Color(if (darkTheme) accent.darkForegroundRgb else accent.lightForegroundRgb),
                onAccentFill = Color(accent.onAccentRgb),
                hairline = Color(if (darkTheme) 0xFF33302B else 0xFFE7E0D5),
                secondaryInk = Color(if (darkTheme) 0xFF9C948A else 0xFF6E665A),
                danger = Color(if (darkTheme) 0xFFFF6B5A else 0xFFC2371F),
                success = Color(if (darkTheme) 0xFF48BB78 else 0xFF25704A),
                pinSwipeFill = Color(0xFF8A6400),
                surfaceRaised = Color(if (darkTheme) 0xFF232220 else 0xFFFCF9F4),
            )
        }
    }

    CompositionLocalProvider(
        LocalYankColors provides extended,
        LocalReduceMotion provides reduceMotion,
        LocalHapticsEnabled provides hapticsEnabled,
    ) {
        MaterialTheme(
            colorScheme = colorScheme,
            shapes = YankShapes,
            typography = YankTypography,
            content = content,
        )
    }
}
