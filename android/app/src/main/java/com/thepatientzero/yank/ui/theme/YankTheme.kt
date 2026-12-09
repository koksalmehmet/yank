// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.theme

import android.content.Context
import android.provider.Settings
import android.util.Log
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.annotation.FontRes
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.foundation.text.selection.TextSelectionColors
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.LocalContentColor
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
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.colorResource
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontLoadingStrategy
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.thepatientzero.yank.R

/** Spacing scale from the redesign boards: 4, 8, 12, 16, 24, 32. */
object YankSpace {
    val s1 = 4.dp
    val s2 = 8.dp
    val s3 = 12.dp
    val s4 = 16.dp
    val s5 = 24.dp
    val s6 = 32.dp
}

object YankRadius {
    val block = 28.dp
    val card = 18.dp
    val field = 14.dp
    val inset = 12.dp
    val keyboardBar = 20.dp
    val smallTile = 11.dp
}

object YankType {
    val meta = 13.sp
    val body = 16.sp
    val title = 22.sp
    val display = 28.sp
    val large = 40.sp
}

object YankControlTarget {
    val touch = 48.dp
    val button = 44.dp
    val phoneRow = 56.dp
    val keyboardRow = 44.dp
    val keyboardBar = 52.dp
}

object YankHairline {
    val width = 1.dp
}

object YankMotion {
    const val QUICK_MS = 120
    const val STATE_MS = 200
    const val NAVIGATION_MS = 280
}

@Immutable
data class YankColors(
    val canvas: Color,
    val card: Color,
    val text: Color,
    val text2: Color,
    val divider: Color,
    val fill: Color,
    val controlBorder: Color,
    val tint: Color,
    val keyboardBackground: Color,
    val swipeTrail: Color,
    val checkedTrack: Color,
    val checkedThumb: Color,
    val bad: Color,
    val success: Color,
    val onSuccess: Color,
    val cardShadow: Color,
    val keyShadow: Color,
    val onGround: Color,
) {
    val ground = Midnight
    val highlight = Tangerine
    val ink = Ink
    val groundWash = Color.White.copy(alpha = 0.10f)
}

private val Midnight = Color(0xFF040444)
private val Tangerine = Color(0xFFFF9B42)
private val Ink = Color(0xFF14110F)
private val Forest = Color(0xFF0F3D2E)
private val SafetyTint = Color(0xFFE8F0DE)
private val LateInk = Color(0xFFA42B18)
private val LateTint = Color(0xFFFFE1D8)

private fun yankColors(dark: Boolean, sand: Color, darkCanvas: Color): YankColors {
    val sandDark = Color(0xFFE7E1D5)
    return YankColors(
        canvas = if (dark) darkCanvas else sand,
        card = if (dark) Color(0xFF26221E) else Color.White,
        text = if (dark) sand else Ink,
        text2 = if (dark) Color(0xFFA89F93) else Color(0xFF625B52),
        divider = if (dark) sand.copy(alpha = 0.10f) else sandDark,
        fill = if (dark) sand.copy(alpha = 0.08f) else sandDark,
        controlBorder = if (dark) Color(0xFF6E675E) else Color(0xFF847F75),
        tint = if (dark) Color(0xFF4D3824) else Color(0xFFFFEBD9),
        keyboardBackground = if (dark) Color(0xFF2B2722) else sandDark,
        swipeTrail = if (dark) Tangerine else Midnight,
        checkedTrack = if (dark) Tangerine else Midnight,
        checkedThumb = if (dark) Ink else Tangerine,
        bad = if (dark) LateTint else LateInk,
        success = if (dark) SafetyTint else Forest,
        onSuccess = if (dark) Forest else SafetyTint,
        cardShadow = if (dark) Color.Black.copy(alpha = 0.7f) else Ink.copy(alpha = 0.25f),
        keyShadow = (if (dark) Color.Black else Ink).copy(alpha = 0.25f),
        onGround = sand,
    )
}

val LocalYankColors = staticCompositionLocalOf<YankColors> { error("YankTheme is required") }

@Composable
fun Modifier.yankCardShadow(): Modifier = dropShadow(
    shape = YankShapes.medium,
    shadow = Shadow(
        radius = 32.dp,
        spread = (-16).dp,
        offset = DpOffset(0.dp, 12.dp),
        color = LocalYankColors.current.cardShadow,
    ),
)

private val FocusOutset = 2.dp

fun Modifier.yankPillFocus(focused: Boolean, color: Color): Modifier {
    if (!focused) return this
    return drawWithContent {
        drawContent()
        val outset = FocusOutset.toPx()
        drawRoundRect(
            color = color,
            topLeft = Offset(-outset, -outset),
            size = Size(size.width + 2 * outset, size.height + 2 * outset),
            cornerRadius = CornerRadius(size.height / 2f + outset),
            style = Stroke(YankHairline.width.toPx()),
        )
    }
}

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

private fun yankScheme(dark: Boolean, colors: YankColors): ColorScheme {
    val base = if (dark) darkColorScheme() else lightColorScheme()
    val elevatedCard = colors.fill.compositeOver(colors.card)
    return base.copy(
        primary = colors.text,
        onPrimary = colors.canvas,
        primaryContainer = colors.tint,
        onPrimaryContainer = colors.text,
        inversePrimary = if (dark) colors.ground else colors.highlight,
        secondary = colors.text2,
        onSecondary = colors.canvas,
        secondaryContainer = colors.highlight,
        onSecondaryContainer = colors.ink,
        tertiary = colors.text,
        onTertiary = colors.canvas,
        tertiaryContainer = colors.tint,
        onTertiaryContainer = colors.text,
        background = colors.canvas,
        onBackground = colors.text,
        surface = colors.card,
        onSurface = colors.text,
        surfaceTint = Color.Transparent,
        surfaceVariant = elevatedCard,
        onSurfaceVariant = colors.text2,
        surfaceDim = colors.canvas,
        surfaceBright = colors.card,
        surfaceContainerLowest = colors.card,
        surfaceContainerLow = colors.card,
        surfaceContainer = colors.card,
        surfaceContainerHigh = colors.card,
        surfaceContainerHighest = elevatedCard,
        outline = colors.controlBorder,
        outlineVariant = colors.divider,
        error = colors.bad,
        onError = if (dark) LateInk else LateTint,
        errorContainer = LateTint,
        onErrorContainer = LateInk,
        inverseSurface = colors.text,
        inverseOnSurface = colors.canvas,
        scrim = Color.Black,
    )
}

private val YankShapes = Shapes(
    extraSmall = RoundedCornerShape(YankRadius.inset),
    small = RoundedCornerShape(YankRadius.field),
    medium = RoundedCornerShape(YankRadius.card),
    large = RoundedCornerShape(YankRadius.card),
    extraLarge = RoundedCornerShape(YankRadius.block),
)

@OptIn(ExperimentalTextApi::class)
private fun variableFont(@FontRes resId: Int, weight: FontWeight) = Font(
    resId = resId,
    weight = weight,
    loadingStrategy = FontLoadingStrategy.OptionalLocal,
    variationSettings = FontVariation.Settings(FontVariation.weight(weight.weight)),
)

private val Bricolage = FontFamily(
    variableFont(R.font.bricolage_grotesque, FontWeight.Bold),
    variableFont(R.font.bricolage_grotesque, FontWeight.ExtraBold),
)

private val DmSans = FontFamily(
    variableFont(R.font.dm_sans, FontWeight.Normal),
    variableFont(R.font.dm_sans, FontWeight.Bold),
)

private fun heading(size: TextUnit, line: TextUnit, weight: FontWeight, tracking: TextUnit) =
    TextStyle(fontFamily = Bricolage, fontSize = size, lineHeight = line, fontWeight = weight, letterSpacing = tracking)

private val Body = TextStyle(
    fontFamily = DmSans,
    fontSize = YankType.body,
    lineHeight = 24.sp,
    fontWeight = FontWeight.Normal,
)
private val Meta = Body.copy(fontSize = YankType.meta, lineHeight = 18.sp)
private val HeadingLarge = heading(YankType.large, 44.sp, FontWeight.ExtraBold, (-0.03).em)
private val HeadingDisplay = heading(YankType.display, 32.sp, FontWeight.ExtraBold, (-0.03).em)
private val HeadingTitle = heading(YankType.title, 28.sp, FontWeight.Bold, (-0.02).em)

val YankSectionLabel = Meta.copy(fontWeight = FontWeight.Bold, letterSpacing = 0.08.em)

private val YankTypography = Typography(
    displayLarge = HeadingLarge,
    displayMedium = HeadingDisplay,
    displaySmall = HeadingDisplay,
    headlineLarge = HeadingDisplay,
    headlineMedium = HeadingTitle,
    headlineSmall = HeadingTitle,
    titleLarge = HeadingTitle,
    titleMedium = heading(YankType.body, 24.sp, FontWeight.Bold, (-0.02).em),
    titleSmall = heading(YankType.meta, 18.sp, FontWeight.Bold, (-0.02).em),
    bodyLarge = Body,
    bodyMedium = Body,
    bodySmall = Meta,
    labelLarge = Body.copy(fontWeight = FontWeight.Bold),
    labelMedium = Meta.copy(fontWeight = FontWeight.Bold),
    labelSmall = Meta.copy(fontWeight = FontWeight.Bold),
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

    val sand = colorResource(R.color.yank_sand)
    val darkCanvas = colorResource(R.color.yank_dark_canvas)
    val colors = remember(darkTheme, sand, darkCanvas) { yankColors(darkTheme, sand, darkCanvas) }
    val scheme = remember(darkTheme, colors) { yankScheme(darkTheme, colors) }

    CompositionLocalProvider(
        LocalYankColors provides colors,
        LocalReduceMotion provides reduceMotion,
    ) {
        MaterialTheme(
            colorScheme = scheme,
            shapes = YankShapes,
            typography = YankTypography,
        ) {
            CompositionLocalProvider(
                LocalContentColor provides colors.text,
                LocalTextSelectionColors provides TextSelectionColors(colors.text, colors.highlight.copy(alpha = 0.4f)),
                content = content,
            )
        }
    }
}
