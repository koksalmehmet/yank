// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.components

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Log
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.ui.theme.LocalYankColors
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Width and height of the mark at the start of a clip row. */
val CLIP_MARK_SIZE = 22.dp
private val PREVIEW_GLYPH = 18.dp
private val PREVIEW_CORNER = 4.dp
private const val THUMBNAIL_SAMPLE_PX = 160

/** The 22 dp leading mark of a clip row: a glyph for text, links and code, a swatch for colours, a thumbnail for images. */
@Composable
fun ClipPreview(
    clip: ClipEntity,
    repository: ClipRepository,
    modifier: Modifier = Modifier,
) {
    val classification = remember(clip.id, clip.type, clip.textContent) {
        ClipRepository.classify(clip)
    }
    val colors = LocalYankColors.current

    when (classification.kind) {
        ClipKind.IMAGE -> {
            val bitmap = produceState<ImageBitmap?>(initialValue = null, clip.imageFilename) {
                val filename = clip.imageFilename ?: return@produceState
                value = withContext(Dispatchers.IO) {
                    val file = repository.imageFileFor(filename)
                    if (!file.exists()) return@withContext null
                    decodeSampledBitmap(file.absolutePath, THUMBNAIL_SAMPLE_PX)?.asImageBitmap()
                }
            }.value
            if (bitmap != null) {
                Image(
                    bitmap = bitmap,
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = modifier
                        .size(CLIP_MARK_SIZE)
                        .clip(RoundedCornerShape(PREVIEW_CORNER)),
                )
            } else {
                ClipGlyph(Icons.Outlined.Image, modifier)
            }
        }

        ClipKind.COLOR -> {
            val colorInt = classification.swatchColorInt
            Box(modifier = modifier.size(CLIP_MARK_SIZE), contentAlignment = Alignment.Center) {
                Box(
                    modifier = Modifier
                        .size(PREVIEW_GLYPH)
                        .clip(RoundedCornerShape(PREVIEW_CORNER))
                        .background(if (colorInt != null) Color(colorInt) else colors.text2),
                )
            }
        }

        ClipKind.LINK -> ClipGlyph(Icons.Outlined.Link, modifier)
        ClipKind.CODE -> ClipGlyph(Icons.Outlined.Code, modifier)
        ClipKind.TEXT -> ClipGlyph(Icons.AutoMirrored.Outlined.Notes, modifier)
    }
}

@Composable
fun ClipGlyph(icon: ImageVector, modifier: Modifier = Modifier) {
    Box(modifier = modifier.size(CLIP_MARK_SIZE), contentAlignment = Alignment.Center) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = LocalYankColors.current.text2,
            modifier = Modifier.size(PREVIEW_GLYPH),
        )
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
