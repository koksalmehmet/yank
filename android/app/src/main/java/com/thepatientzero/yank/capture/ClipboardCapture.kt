// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.os.Process
import android.util.Log
import androidx.core.content.FileProvider
import com.thepatientzero.yank.data.ClipEntity
import com.thepatientzero.yank.data.ClipRepository
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.data.LinkCleaner
import com.thepatientzero.yank.data.RetentionPeriod
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.util.UUID

sealed interface CaptureResult {
    data class Saved(val clip: ClipEntity) : CaptureResult
    data object SkippedSensitive : CaptureResult
    data object SkippedDuplicate : CaptureResult
    data object Empty : CaptureResult
    data class FailedImageRead(val reason: String) : CaptureResult
}

sealed interface ImageReadOutcome {
    data class Success(val bytes: ByteArray) : ImageReadOutcome
    data object TooLarge : ImageReadOutcome
    data object InvalidOrUnreadable : ImageReadOutcome
}

object ClipboardCapture {
    private const val LEGACY_IS_SENSITIVE_KEY = "android.content.extra.IS_SENSITIVE"
    private const val EXTRA_SELF_COPY_ID = "com.thepatientzero.yank.SELF_COPY_ID"
    private const val MAX_IMAGE_BYTES = 16 * 1024 * 1024
    private const val MAX_IMAGE_DIMENSION = 16_384
    private const val IO_BUFFER_SIZE = 8192
    private const val TAG = "YankClipboardCapture"

    fun isSensitive(description: ClipDescription?): Boolean {
        val extras: PersistableBundle = description?.extras ?: return false
        val sensitiveKey = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ClipDescription.EXTRA_IS_SENSITIVE
        } else {
            LEGACY_IS_SENSITIVE_KEY
        }
        return extras.getBoolean(sensitiveKey, false) || extras.getBoolean(LEGACY_IS_SENSITIVE_KEY, false)
    }

    /** Whether another app may hand Yank this stream: a content link it granted read access to, and not one of Yank's own. */
    fun isAllowedExternalFileUri(context: Context, uri: Uri, intentFlags: Int): Boolean {
        if (!"content".equals(uri.scheme, ignoreCase = true)) return false
        val authority = uri.authority?.takeIf { it.isNotBlank() } ?: return false
        if ((intentFlags and Intent.FLAG_GRANT_READ_URI_PERMISSION) == 0) return false
        val ownAuthority = "${context.packageName}.fileprovider"
        if (authority.equals(ownAuthority, ignoreCase = true)) return false
        val providerInfo = context.packageManager.resolveContentProvider(authority, 0)
        if (providerInfo != null && providerInfo.applicationInfo?.uid == Process.myUid()) return false
        if (providerInfo != null && providerInfo.packageName == context.packageName) return false
        return true
    }

    fun isAllowedExternalImageUri(context: Context, uri: Uri, intentFlags: Int): Boolean {
        if (!isAllowedExternalFileUri(context, uri, intentFlags)) return false
        val resolvedType = try {
            context.contentResolver.getType(uri)
        } catch (error: Exception) {
            Log.w(TAG, "Unable to inspect shared URI MIME type: ${error.message}")
            return false
        }
        if (resolvedType != null && !resolvedType.startsWith("image/", ignoreCase = true)) return false
        return true
    }

    suspend fun captureCurrentClipboard(
        context: Context,
        repository: ClipRepository,
        sourceLabel: String = "Clipboard",
        retention: RetentionPeriod? = null,
        forgetSensitive: Boolean = true,
    ): CaptureResult {
        if (retention != null) {
            repository.pruneHistory(retention)
        }
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            ?: return CaptureResult.Empty
        val clip = manager.primaryClip ?: return CaptureResult.Empty
        if (clip.itemCount == 0) return CaptureResult.Empty
        val description = clip.description
        if (forgetSensitive && isSensitive(description)) return CaptureResult.SkippedSensitive

        val selfCopyNonce = description?.extras?.getString(EXTRA_SELF_COPY_ID)
        if (selfCopyNonce != null && selfCopyNonce == repository.lastSelfCopyNonce) {
            return CaptureResult.SkippedDuplicate
        }

        val item = clip.getItemAt(0)
        val uri = item.uri
        if (uri != null) {
            val isImage = withContext(Dispatchers.IO) { isImageClip(context, description, uri) }
            if (isImage) {
                return when (val outcome = withContext(Dispatchers.IO) { readValidatedImageBytes(context, uri) }) {
                    is ImageReadOutcome.Success -> {
                        val saved = repository.saveImageClip(
                            bytes = outcome.bytes,
                            title = description?.label?.toString()?.takeIf { it.isNotBlank() },
                            sourceApp = sourceLabel,
                        )
                        if (saved != null && retention != null) {
                            repository.pruneHistory(retention)
                        }
                        ClipboardAutoClear.arm(context)
                        if (saved != null) CaptureResult.Saved(saved) else CaptureResult.SkippedDuplicate
                    }
                    ImageReadOutcome.TooLarge ->
                        CaptureResult.FailedImageRead("Image is too large to save")
                    ImageReadOutcome.InvalidOrUnreadable ->
                        CaptureResult.FailedImageRead("Could not read image from clipboard")
                }
            }
        }

        val text = withContext(Dispatchers.IO) {
            item.coerceToText(context)?.toString()?.trimEnd('\u0000')
        } ?: return CaptureResult.Empty
        if (text.isBlank()) return CaptureResult.Empty

        val label = description?.label?.toString()?.takeIf {
            it.isNotBlank() && it != "Yank" && !it.startsWith("text")
        }
        val saved = repository.saveTextClip(
            text = text,
            sourceApp = label ?: sourceLabel,
        )
        if (saved != null && retention != null) {
            repository.pruneHistory(retention)
        }
        val clean = cleanLinkForCopy(context, text)
        if (clean != text) {
            // The original stays in history; the clipboard now holds the link without tracking.
            copyPlainText(context, repository, clean)
        } else {
            ClipboardAutoClear.arm(context)
        }
        return if (saved != null) CaptureResult.Saved(saved) else CaptureResult.SkippedDuplicate
    }

    /** The link to put on the clipboard for [text]: without tracking when the setting is on, else [text] itself. */
    fun cleanLinkForCopy(context: Context, text: String): String {
        val settings = (context.applicationContext as? YankApplication)?.settingsStore?.settings?.value
        if (settings?.cleanLinks != true) return text
        val cleaner = linkCleaner ?: try {
            LinkCleaner.load(context.applicationContext).also { linkCleaner = it }
        } catch (error: Exception) {
            Log.w(TAG, "Unable to read the link rules: ${error.message}", error)
            return text
        }
        return cleaner.clean(text)
    }

    @Volatile
    private var linkCleaner: LinkCleaner? = null

    suspend fun copyToClipboard(
        context: Context,
        repository: ClipRepository,
        clip: ClipEntity,
        plainTextOnly: Boolean = false,
    ): Boolean {
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return false
        if (clip.type == ClipRepository.TYPE_IMAGE && !plainTextOnly && clip.imageFilename != null) {
            val file = repository.imageFileFor(clip.imageFilename)
            if (file.exists()) {
                return try {
                    val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
                    val data = ClipData.newUri(context.contentResolver, "Yank", uri)
                    val nonce = UUID.randomUUID().toString()
                    data.description.extras = PersistableBundle().apply { putString(EXTRA_SELF_COPY_ID, nonce) }
                    repository.lastSelfCopyNonce = nonce
                    manager.setPrimaryClip(data)
                    ClipboardAutoClear.arm(context)
                    true
                } catch (error: Exception) {
                    Log.w(TAG, "Unable to copy image clip to clipboard: ${error.message}", error)
                    false
                }
            }
        }
        val raw = repository.fullTextFor(clip) ?: return false
        val text = cleanLinkForCopy(context, if (plainTextOnly) stripFormatting(raw) else raw)
        return copyPlainText(context, repository, text, sensitive = false)
    }

    fun copyPlainText(
        context: Context,
        repository: ClipRepository,
        text: String,
        sensitive: Boolean = false,
    ): Boolean {
        val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return false
        return try {
            val data = ClipData.newPlainText("Yank", text)
            val extras = PersistableBundle()
            if (sensitive) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                }
                extras.putBoolean(LEGACY_IS_SENSITIVE_KEY, true)
            } else {
                val nonce = UUID.randomUUID().toString()
                extras.putString(EXTRA_SELF_COPY_ID, nonce)
                repository.lastSelfCopyNonce = nonce
            }
            data.description.extras = extras
            manager.setPrimaryClip(data)
            ClipboardAutoClear.arm(context)
            true
        } catch (error: Exception) {
            Log.w(TAG, "Unable to write clipboard text: ${error.message}", error)
            false
        }
    }

    fun readValidatedImageBytes(context: Context, uri: Uri): ImageReadOutcome {
        val bytes = try {
            context.contentResolver.openInputStream(uri)?.use { input ->
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(IO_BUFFER_SIZE)
                var total = 0
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    total += read
                    if (total > MAX_IMAGE_BYTES) return ImageReadOutcome.TooLarge
                    out.write(buffer, 0, read)
                }
                out.toByteArray()
            } ?: return ImageReadOutcome.InvalidOrUnreadable
        } catch (error: Exception) {
            Log.w(TAG, "Unable to read image URI: ${error.message}", error)
            return ImageReadOutcome.InvalidOrUnreadable
        }

        if (bytes.isEmpty() || !isValidImagePayload(bytes)) {
            return ImageReadOutcome.InvalidOrUnreadable
        }
        return ImageReadOutcome.Success(bytes)
    }

    fun isValidImagePayload(bytes: ByteArray): Boolean {
        return try {
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            opts.outWidth in 1..MAX_IMAGE_DIMENSION &&
                opts.outHeight in 1..MAX_IMAGE_DIMENSION &&
                opts.outMimeType?.startsWith("image/", ignoreCase = true) == true
        } catch (error: Exception) {
            Log.w(TAG, "Image payload validation failed: ${error.message}")
            false
        }
    }

    private fun stripFormatting(text: String): String {
        return text
            .replace("\r\n", "\n")
            .replace('\u00A0', ' ')
            .trim()
    }

    private fun isImageClip(context: Context, description: ClipDescription?, uri: Uri): Boolean {
        if (description != null) {
            for (i in 0 until description.mimeTypeCount) {
                if (description.getMimeType(i).startsWith("image/", ignoreCase = true)) return true
            }
        }
        val resolved = try {
            context.contentResolver.getType(uri)
        } catch (error: Exception) {
            Log.w(TAG, "Unable to resolve clipboard URI type: ${error.message}")
            null
        }
        return resolved?.startsWith("image/", ignoreCase = true) == true
    }
}
