// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.drawable.Drawable
import android.util.Log
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Public
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.graphics.drawable.toBitmap
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankRadius
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun ClipPreview(
    clip: ClipEntity,
    repository: ClipRepository,
    modifier: Modifier = Modifier,
    size: Dp = 40.dp,
) {
    val classification = remember(clip.id, clip.type, clip.textContent) {
        ClipRepository.classify(clip)
    }
    val yankColors = LocalYankColors.current
    val context = LocalContext.current

    val cornerRadius = if (size >= 32.dp) YankRadius.md else YankRadius.xs

    when (classification.kind) {
        ClipKind.IMAGE -> {
            val bitmap = produceState<ImageBitmap?>(initialValue = null, clip.imageFilename) {
                val filename = clip.imageFilename ?: return@produceState
                value = withContext(Dispatchers.IO) {
                    val file = repository.imageFileFor(filename)
                    if (!file.exists()) return@withContext null
                    decodeSampledBitmap(file.absolutePath, 160)?.asImageBitmap()
                }
            }.value

            Box(
                modifier = modifier
                    .size(size)
                    .clip(RoundedCornerShape(cornerRadius))
                    .background(MaterialTheme.colorScheme.surfaceContainerHigh),
                contentAlignment = Alignment.Center,
            ) {
                if (bitmap != null) {
                    Image(
                        bitmap = bitmap,
                        contentDescription = null,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier.size(size),
                    )
                } else {
                    Icon(
                        imageVector = Icons.Outlined.Image,
                        contentDescription = null,
                        tint = yankColors.secondaryInk,
                        modifier = Modifier.size(size * 0.55f),
                    )
                }
            }
        }

        ClipKind.COLOR -> {
            val colorInt = classification.swatchColorInt ?: 0xFF3B82F6.toInt()
            Box(
                modifier = modifier
                    .size(size)
                    .clip(RoundedCornerShape(cornerRadius))
                    .background(Color(colorInt))
                    .border(0.5.dp, yankColors.hairline, RoundedCornerShape(cornerRadius)),
            )
        }

        ClipKind.LINK -> {
            Box(
                modifier = modifier
                    .size(size)
                    .clip(CircleShape)
                    .border(1.dp, yankColors.hairline, CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = Icons.Outlined.Public,
                    contentDescription = null,
                    tint = yankColors.secondaryInk,
                    modifier = Modifier.size(size * 0.58f),
                )
            }
        }

        ClipKind.CODE -> {
            Box(
                modifier = modifier.size(size),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = "\$_",
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.Medium,
                    fontSize = if (size >= 36.dp) 16.sp else 12.sp,
                    color = yankColors.secondaryInk,
                )
            }
        }

        ClipKind.TEXT -> {
            val appIcon = produceState<ImageBitmap?>(initialValue = null, clip.sourcePackage) {
                val pkg = clip.sourcePackage ?: return@produceState
                value = withContext(Dispatchers.IO) {
                    try {
                        val drawable: Drawable = context.packageManager.getApplicationIcon(pkg)
                        drawable.toBitmap(96, 96, Bitmap.Config.ARGB_8888).asImageBitmap()
                    } catch (error: Exception) {
                        Log.w(CLIP_PREVIEW_TAG, "Unable to load app icon for $pkg: ${error.message}")
                        null
                    }
                }
            }.value

            if (appIcon != null) {
                Image(
                    bitmap = appIcon,
                    contentDescription = null,
                    modifier = modifier
                        .size(size)
                        .clip(RoundedCornerShape(YankRadius.md)),
                )
            } else {
                Box(
                    modifier = modifier.size(size),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = Icons.Outlined.Description,
                        contentDescription = null,
                        tint = yankColors.secondaryInk,
                        modifier = Modifier.size(size * 0.56f),
                    )
                }
            }
        }
    }
}

internal fun decodeSampledBitmap(path: String, reqSize: Int): Bitmap? {
    return try {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, opts)
        var sample = 1
        while (opts.outWidth / sample > reqSize * 2 || opts.outHeight / sample > reqSize * 2) {
            sample *= 2
        }
        BitmapFactory.decodeFile(
            path,
            BitmapFactory.Options().apply { inSampleSize = sample },
        )
    } catch (error: Exception) {
        Log.w(CLIP_PREVIEW_TAG, "Unable to decode clip thumbnail at $path: ${error.message}", error)
        null
    }
}

private const val CLIP_PREVIEW_TAG = "YankClipPreview"
