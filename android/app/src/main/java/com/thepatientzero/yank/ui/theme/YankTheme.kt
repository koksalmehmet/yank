// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.theme

import android.content.Context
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

/** Spacing scale from the redesign boards: 4, 8, 12, 16, 24, 32, 48. */
object YankSpace {
    val s1 = 4.dp
    val s2 = 8.dp
    val s3 = 12.dp
    val s4 = 16.dp
    val s5 = 24.dp
    val s6 = 32.dp
    val s7 = 48.dp
}

object YankRadius {
    val row = 8.dp
    val group = 14.dp
    val sheet = 20.dp
    val keyboardKey = 8.dp
    val keyboardList = 12.dp
    val field = 12.dp
}

/** Touch type scale from the boards: meta 13, body 17, title 20, display 28. */
object YankType {
    val meta = 13.sp
    val body = 17.sp
    val title = 20.sp
    val display = 28.sp
    val code = 15.sp
}

object YankControlTarget {
    val touch = 48.dp
}

object YankHairline {
    val width = 0.5.dp
}

object YankMotion {
    const val QUICK_MS = 120
    const val STATE_MS = 200
    const val NAVIGATION_MS = 280
}

@Immutable
data class YankColors(
    val accent: Color,
    val accentInk: Color,
    val accentText: Color,
    val accentSoft: Color,
    val text2: Color,
    val line: Color,
    val field: Color,
    val group: Color,
    val segmentBorder: Color,
    val ok: Color,
    val bad: Color,
    val keyboardBackground: Color,
    val keyboardKey: Color,
)

private val LightYankColors = YankColors(
    accent = Color(0xFFF2A900),
    accentInk = Color(0xFF1F1600),
    accentText = Color(0xFF8A5A00),
    accentSoft = Color(0xFFF2A900).copy(alpha = 0.18f),
    text2 = Color(0xFF6B6B70),
    line = Color(0x17000000),
    field = Color(0xFFEEEEF1),
    group = Color(0xFFF5F5F7),
    segmentBorder = Color(0xFF79747E),
    ok = Color(0xFF1E7F45),
    bad = Color(0xFFC2342C),
    keyboardBackground = Color(0xFFE8E8EC),
    keyboardKey = Color(0xFFACB0BA),
)

private val DarkYankColors = YankColors(
    accent = Color(0xFFF2A900),
    accentInk = Color(0xFF1F1600),
    accentText = Color(0xFFF2B533),
    accentSoft = Color(0xFFF2A900).copy(alpha = 0.24f),
    text2 = Color(0xFFA1A1A6),
    line = Color(0x1AFFFFFF),
    field = Color(0xFF353537),
    group = Color(0xFF232325),
    segmentBorder = Color(0xFF938F99),
    ok = Color(0xFF48BB78),
    bad = Color(0xFFFF6B5A),
    keyboardBackground = Color(0xFF2A2A2D),
    keyboardKey = Color(0xFF4A4A50),
)

val LocalYankColors = staticCompositionLocalOf { LightYankColors }

val LocalReduceMotion = staticCompositionLocalOf { false }

fun isReduceMotionEnabled(context: Context): Boolean {
    return try {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    } catch (error: Exception) {
        Log.w(THEME_TAG, "Unable to read animation scale setting: ${error.message}")
        false
    }
}

private const val THEME_TAG = "YankTheme"

fun performYankHaptic(view: View, kind: YankHaptic) {
    val constant = when (kind) {
        YankHaptic.TAP -> HapticFeedbackConstants.CLOCK_TICK
        YankHaptic.CONFIRM -> HapticFeedbackConstants.CONFIRM
        YankHaptic.LONG_PRESS -> HapticFeedbackConstants.LONG_PRESS
        YankHaptic.REJECT -> HapticFeedbackConstants.REJECT
    }
    view.performHapticFeedback(constant)
}

enum class YankHaptic { TAP, CONFIRM, LONG_PRESS, REJECT }

private fun yankLightScheme(c: YankColors): ColorScheme = lightColorScheme(
    primary = c.accent,
    onPrimary = c.accentInk,
    primaryContainer = c.accentSoft,
    onPrimaryContainer = Color(0xFF1D1D1F),
    secondary = c.text2,
    onSecondary = Color.White,
    secondaryContainer = c.accentSoft,
    onSecondaryContainer = Color(0xFF1D1D1F),
    background = Color.White,
    onBackground = Color(0xFF1D1D1F),
    surface = Color.White,
    onSurface = Color(0xFF1D1D1F),
    surfaceVariant = c.field,
    onSurfaceVariant = c.text2,
    surfaceContainerLowest = Color.White,
    surfaceContainerLow = c.group,
    surfaceContainer = c.group,
    surfaceContainerHigh = c.field,
    surfaceContainerHighest = c.field,
    outline = c.segmentBorder,
    outlineVariant = Color(0x17000000),
    error = c.bad,
    onError = Color.White,
    inverseSurface = Color(0xFF1D1D1F),
    inverseOnSurface = Color.White,
    scrim = Color.Black,
)

private fun yankDarkScheme(c: YankColors): ColorScheme = darkColorScheme(
    primary = c.accent,
    onPrimary = c.accentInk,
    primaryContainer = c.accentSoft,
    onPrimaryContainer = Color(0xFFF2F2F4),
    secondary = c.text2,
    onSecondary = Color(0xFF1C1C1E),
    secondaryContainer = c.accentSoft,
    onSecondaryContainer = Color(0xFFF2F2F4),
    background = Color(0xFF1C1C1E),
    onBackground = Color(0xFFF2F2F4),
    surface = Color(0xFF1C1C1E),
    onSurface = Color(0xFFF2F2F4),
    surfaceVariant = c.field,
    onSurfaceVariant = c.text2,
    surfaceContainerLowest = Color(0xFF161618),
    surfaceContainerLow = c.group,
    surfaceContainer = c.group,
    surfaceContainerHigh = c.field,
    surfaceContainerHighest = c.field,
    outline = c.segmentBorder,
    outlineVariant = Color(0x1AFFFFFF),
    error = c.bad,
    onError = Color(0xFF1C1C1E),
    inverseSurface = Color(0xFFF2F2F4),
    inverseOnSurface = Color(0xFF1C1C1E),
    scrim = Color.Black,
)

private val YankShapes = Shapes(
    extraSmall = RoundedCornerShape(YankRadius.row),
    small = RoundedCornerShape(YankRadius.row),
    medium = RoundedCornerShape(YankRadius.group),
    large = RoundedCornerShape(YankRadius.group),
    extraLarge = RoundedCornerShape(YankRadius.sheet),
)

private val BODY_LINE = 24.sp
private val META_LINE = 18.sp

private val YankTypography = Typography(
    displaySmall = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.display, lineHeight = 36.sp),
    headlineMedium = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.title, lineHeight = 28.sp, fontWeight = FontWeight.SemiBold),
    titleLarge = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.title, lineHeight = 28.sp, fontWeight = FontWeight.SemiBold),
    titleMedium = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.body, lineHeight = BODY_LINE, fontWeight = FontWeight.Medium),
    titleSmall = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.meta, lineHeight = META_LINE, fontWeight = FontWeight.Medium),
    bodyLarge = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.body, lineHeight = BODY_LINE),
    bodyMedium = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.meta, lineHeight = META_LINE),
    bodySmall = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.meta, lineHeight = META_LINE),
    labelLarge = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.body, lineHeight = BODY_LINE, fontWeight = FontWeight.Medium),
    labelMedium = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.meta, lineHeight = META_LINE, fontWeight = FontWeight.Medium),
    labelSmall = TextStyle(fontFamily = FontFamily.SansSerif, fontSize = YankType.meta, lineHeight = META_LINE, fontWeight = FontWeight.Medium),
)

@Composable
fun YankTheme(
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

    val colors = if (darkTheme) DarkYankColors else LightYankColors
    val scheme = if (darkTheme) yankDarkScheme(colors) else yankLightScheme(colors)

    CompositionLocalProvider(
        LocalYankColors provides colors,
        LocalReduceMotion provides reduceMotion,
    ) {
        MaterialTheme(
            colorScheme = scheme,
            shapes = YankShapes,
            typography = YankTypography,
            content = content,
        )
    }
}
