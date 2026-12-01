// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.thepatientzero.yank.YankApplication

class SyncWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {
    override suspend fun doWork(): Result {
        val app = applicationContext as? YankApplication ?: return Result.failure()
        if (!app.syncEngine.isConnected()) return Result.success()
        val outcome = app.syncEngine.syncNow()
        return if (outcome.isSuccess) Result.success() else Result.retry()
    }
}
