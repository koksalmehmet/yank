// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.ui.clips

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.outlined.BookmarkAdd
import androidx.compose.material.icons.outlined.BookmarkBorder
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.IosShare
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipKind
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.data.SavedContent
import com.thepatientzero.yank.ui.components.YankSecondaryButton
import com.thepatientzero.yank.ui.components.YankTextField
import com.thepatientzero.yank.ui.components.decodeSampledBitmap
import com.thepatientzero.yank.ui.theme.LocalYankColors
import com.thepatientzero.yank.ui.theme.YankHairline
import com.thepatientzero.yank.ui.theme.YankRadius
import com.thepatientzero.yank.ui.theme.YankSpace
import com.thepatientzero.yank.ui.theme.YankType
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private const val PREVIEW_TEXT_LIMIT = 100_000
private const val SHEET_IMAGE_SAMPLE_PX = 1024
private const val FULL_IMAGE_SAMPLE_PX = 2048
private val PREVIEW_MAX_HEIGHT = 240.dp
private val ACTION_MIN_HEIGHT = 56.dp
private val ACTION_ICON = 24.dp

/** The actions on one clip, in the order every platform uses; Delete is last. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ClipActionsSheet(
    clip: ClipEntity,
    repository: ClipRepository,
    canShareLink: Boolean,
    onDismiss: () -> Unit,
    onOpenImage: () -> Unit,
    onCopy: () -> Unit,
    onSave: () -> Unit,
    onSaveAsSnippet: () -> Unit,
    onRemoveFromSaved: () -> Unit,
    onEdit: () -> Unit,
    onShareLink: () -> Unit,
    onDelete: () -> Unit,
) {
    val colors = LocalYankColors.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isCode = remember(clip.id, clip.type, clip.textContent) {
        ClipRepository.classify(clip).kind == ClipKind.CODE
    }
    val isImage = clip.type == ClipRepository.TYPE_IMAGE

    var previewText by remember(clip.id, clip.textContent, clip.textFilename) {
        mutableStateOf(
            clip.textContent?.trim().takeIf { !it.isNullOrEmpty() } ?: ClipRepository.displayTitle(clip),
        )
    }
    LaunchedEffect(clip.id, clip.textFilename) {
        if (clip.textFilename == null) return@LaunchedEffect
        val full = repository.fullTextFor(clip)?.trim().orEmpty()
        if (full.isNotEmpty()) {
            previewText = full.take(PREVIEW_TEXT_LIMIT)
        }
    }

    val imageBitmap = produceState<ImageBitmap?>(initialValue = null, clip.id, clip.imageFilename) {
        if (!isImage) return@produceState
        val filename = clip.imageFilename ?: return@produceState
        value = withContext(Dispatchers.IO) {
            val file = repository.imageFileFor(filename)
            if (!file.exists()) return@withContext null
            decodeSampledBitmap(file.absolutePath, SHEET_IMAGE_SAMPLE_PX)?.asImageBitmap()
        }
    }.value

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = MaterialTheme.colorScheme.surface,
        shape = RoundedCornerShape(topStart = YankRadius.block, topEnd = YankRadius.block),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(bottom = YankSpace.s3),
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = YankSpace.s4)
                    .clip(RoundedCornerShape(YankRadius.card))
                    .background(colors.fill)
                    .then(if (isImage && imageBitmap != null) Modifier.clickable(onClick = onOpenImage) else Modifier)
                    .padding(YankSpace.s4),
            ) {
                if (isImage) {
                    if (imageBitmap != null) {
                        Image(
                            bitmap = imageBitmap,
                            contentDescription = ClipRepository.displayTitle(clip),
                            contentScale = ContentScale.Fit,
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = PREVIEW_MAX_HEIGHT)
                                .clip(RoundedCornerShape(YankRadius.inset)),
                        )
                    } else {
                        Text(
                            text = "Image is not on this phone.",
                            fontSize = YankType.body,
                            color = colors.text2,
                        )
                    }
                } else {
                    Text(
                        text = previewText,
                        fontSize = YankType.body,
                        fontFamily = if (isCode) FontFamily.Monospace else null,
                        modifier = Modifier
                            .heightIn(max = PREVIEW_MAX_HEIGHT)
                            .verticalScroll(rememberScrollState()),
                    )
                    if (clip.type == ClipRepository.TYPE_TEXT) {
                        YankSecondaryButton(
                            onClick = onEdit,
                            modifier = Modifier.align(Alignment.End),
                        ) {
                            Text(text = "Edit…", color = colors.text)
                        }
                    }
                }
            }

            ActionRow(Icons.Outlined.ContentCopy, "Copy", onCopy)
            if (clip.isPinned) {
                ActionRow(Icons.Filled.Bookmark, "Remove from Saved", onRemoveFromSaved)
            } else {
                ActionRow(Icons.Outlined.BookmarkBorder, "Save", onSave)
                if (SavedContent.textOf(clip) != null) ActionRow(Icons.Outlined.BookmarkAdd, "Save as snippet…", onSaveAsSnippet)
            }
            if (canShareLink) {
                ActionRow(Icons.Outlined.IosShare, "Share link", onShareLink)
            }
            HorizontalDivider(
                modifier = Modifier.padding(vertical = YankSpace.s1),
                thickness = YankHairline.width,
                color = colors.divider,
            )
            ActionRow(Icons.Outlined.Delete, "Delete", onDelete)
        }
    }
}

@Composable
private fun ActionRow(icon: ImageVector, label: String, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = ACTION_MIN_HEIGHT)
            .clickable(onClick = onClick)
            .padding(horizontal = YankSpace.s4),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(YankSpace.s4),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = LocalYankColors.current.text2,
            modifier = Modifier.size(ACTION_ICON),
        )
        Text(text = label, fontSize = YankType.body)
    }
}

@Composable
internal fun ImagePreviewDialog(
    clip: ClipEntity,
    repository: ClipRepository,
    appLockEnabled: Boolean,
    onDismiss: () -> Unit,
) {
    val bitmap = produceState<ImageBitmap?>(initialValue = null, clip.id, clip.imageFilename) {
        val filename = clip.imageFilename ?: return@produceState
        value = withContext(Dispatchers.IO) {
            val file = repository.imageFileFor(filename)
            if (!file.exists()) return@withContext null
            decodeSampledBitmap(file.absolutePath, FULL_IMAGE_SAMPLE_PX)?.asImageBitmap()
        }
    }.value

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            securePolicy = if (appLockEnabled) SecureFlagPolicy.SecureOn else SecureFlagPolicy.Inherit,
        ),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .statusBarsPadding()
                .navigationBarsPadding(),
        ) {
            if (bitmap != null) {
                Image(
                    bitmap = bitmap,
                    contentDescription = ClipRepository.displayTitle(clip),
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(YankSpace.s4),
                )
            }
            IconButton(
                onClick = onDismiss,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(YankSpace.s2),
            ) {
                Icon(
                    imageVector = Icons.Outlined.Close,
                    contentDescription = "Close",
                    tint = Color.White,
                )
            }
        }
    }
}

@Composable
internal fun EditClipDialog(
    initialText: String,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var text by remember(initialText) { mutableStateOf(initialText) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Edit clip") },
        text = {
            YankTextField(
                value = text,
                onValueChange = { text = it },
                minLines = 3,
                maxLines = 8,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            YankSecondaryButton(
                enabled = text.isNotBlank(),
                onClick = { onSave(text) },
            ) {
                Text("Save")
            }
        },
        dismissButton = {
            YankSecondaryButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}
