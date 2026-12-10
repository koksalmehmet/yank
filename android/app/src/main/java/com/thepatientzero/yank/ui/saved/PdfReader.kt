// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.saved

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import android.util.Log
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException

private const val PDF_TAG = "YankPdfReader"
private val PAGE_GAP = YankSpace.s3

internal class PdfPages private constructor(
    private val descriptor: ParcelFileDescriptor,
    private val renderer: PdfRenderer,
) : AutoCloseable {
    private val monitor = Any()
    private var closed = false

    val pageCount: Int = renderer.pageCount

    suspend fun aspectOf(index: Int): Float? = withContext(Dispatchers.IO) {
        synchronized(monitor) {
            if (closed) null else renderer.openPage(index).use { page -> page.width.toFloat() / page.height.toFloat() }
        }
    }

    suspend fun render(index: Int, widthPx: Int): ImageBitmap? = withContext(Dispatchers.IO) {
        synchronized(monitor) {
            if (closed) {
                null
            } else {
                renderer.openPage(index).use { page ->
                    val heightPx = (widthPx.toFloat() * page.height / page.width).toInt().coerceAtLeast(1)
                    val bitmap = Bitmap.createBitmap(widthPx, heightPx, Bitmap.Config.ARGB_8888)
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    bitmap.asImageBitmap()
                }
            }
        }
    }

    override fun close() {
        synchronized(monitor) {
            if (closed) return
            closed = true
            renderer.close()
            descriptor.close()
        }
    }

    companion object {
        fun open(file: File): PdfPages? {
            val descriptor = try {
                ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            } catch (error: IOException) {
                Log.w(PDF_TAG, "Could not open the file: ${error.message}")
                return null
            }
            return try {
                PdfPages(descriptor, PdfRenderer(descriptor))
            } catch (error: IOException) {
                Log.w(PDF_TAG, "Could not read the PDF: ${error.message}")
                descriptor.close()
                null
            } catch (error: SecurityException) {
                Log.w(PDF_TAG, "The PDF is protected: ${error.message}")
                descriptor.close()
                null
            }
        }
    }
}

private sealed interface PdfOpening {
    data object Loading : PdfOpening
    data object Unreadable : PdfOpening
    data class Ready(val pages: PdfPages) : PdfOpening
}

@Composable
internal fun PdfReader(file: File, onUnreadable: () -> Unit, modifier: Modifier = Modifier) {
    val opening by produceState<PdfOpening>(initialValue = PdfOpening.Loading, file) {
        var pages: PdfPages? = null
        try {
            withContext(Dispatchers.IO) { pages = PdfPages.open(file) }
            val opened = pages
            if (opened != null && opened.pageCount > 0) {
                value = PdfOpening.Ready(opened)
                pages = null
            } else {
                value = PdfOpening.Unreadable
            }
        } finally {
            pages?.close()
        }
    }
    val current = opening
    DisposableEffect(current) { onDispose { (current as? PdfOpening.Ready)?.pages?.close() } }
    LaunchedEffect(current) { if (current is PdfOpening.Unreadable) onUnreadable() }
    val colors = LocalYankColors.current
    if (current !is PdfOpening.Ready) {
        Box(modifier = modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Text(if (current is PdfOpening.Loading) "Opening…" else "This PDF cannot be shown here.", fontSize = YankType.body, color = colors.text2)
        }
        return
    }
    BoxWithConstraints(modifier = modifier.fillMaxSize()) {
        val widthPx = with(LocalDensity.current) { maxWidth.roundToPx() }
        LazyColumn(modifier = Modifier.fillMaxSize()) {
            items(count = current.pages.pageCount, key = { it }) { index ->
                PdfPage(current.pages, index, widthPx)
            }
        }
    }
}

@Composable
private fun PdfPage(pages: PdfPages, index: Int, widthPx: Int) {
    val colors = LocalYankColors.current
    val aspect by produceState(initialValue = A4_ASPECT, pages, index) { pages.aspectOf(index)?.let { value = it } }
    val bitmap by produceState<ImageBitmap?>(initialValue = null, pages, index, widthPx) { value = pages.render(index, widthPx) }
    Column(modifier = Modifier.fillMaxWidth().padding(bottom = PAGE_GAP)) {
        Box(modifier = Modifier.fillMaxWidth().aspectRatio(aspect)) {
            bitmap?.let {
                Image(bitmap = it, contentDescription = "Page ${index + 1}", contentScale = ContentScale.FillWidth, modifier = Modifier.fillMaxSize())
            }
        }
        Text(
            text = "Page ${index + 1} of ${pages.pageCount}",
            fontSize = YankType.meta,
            color = colors.text2,
            modifier = Modifier.padding(horizontal = YankSpace.s4, vertical = YankSpace.s1),
        )
    }
}

private const val A4_ASPECT = 0.707f
