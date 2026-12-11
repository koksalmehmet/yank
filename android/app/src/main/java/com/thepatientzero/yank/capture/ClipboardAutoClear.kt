// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.capture

import android.content.ClipboardManager
import android.content.Context
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import com.thepatientzero.yank.YankApplication
import java.util.concurrent.TimeUnit

/**
 * Empties the system clipboard a set time after a copy that Yank saw or made. Every copy restarts the wait. The time
 * is the synced setting "Empty the clipboard in"; zero means never.
 */
object ClipboardAutoClear {
    private const val WORK_NAME = "yank_clipboard_auto_clear"

    /** Starts the wait again, or stops it when the setting is off. */
    fun arm(context: Context) {
        val seconds = (context.applicationContext as? YankApplication)?.settingsStore?.settings?.value?.autoClearSeconds ?: 0
        val work = WorkManager.getInstance(context.applicationContext)
        if (seconds <= 0) {
            work.cancelUniqueWork(WORK_NAME)
            return
        }
        val request = OneTimeWorkRequestBuilder<ClipboardClearWorker>()
            .setInitialDelay(seconds.toLong(), TimeUnit.SECONDS)
            .build()
        work.enqueueUniqueWork(WORK_NAME, ExistingWorkPolicy.REPLACE, request)
    }
}

class ClipboardClearWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        val manager = applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            ?: return Result.failure()
        manager.clearPrimaryClip()
        return Result.success()
    }
}
