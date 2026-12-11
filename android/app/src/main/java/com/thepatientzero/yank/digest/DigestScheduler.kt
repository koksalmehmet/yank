// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.digest

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.thepatientzero.yank.MainActivity
import com.thepatientzero.yank.R
import com.thepatientzero.yank.YankApplication
import com.thepatientzero.yank.data.DigestSetting
import com.thepatientzero.yank.sync.NoticeNotifier
import java.time.Duration
import java.time.ZonedDateTime
import java.util.concurrent.TimeUnit

private const val MINUTES_PER_HOUR = 60

/** Runs the digest once a day at the time the person picked, in this phone's own time zone. */
object DigestScheduler {
    private const val WORK_NAME = "yank_daily_digest"

    /** Plans the next run, or cancels the plan when the digest is off. Safe to call again with the same setting. */
    fun schedule(context: Context, setting: DigestSetting) {
        val work = WorkManager.getInstance(context)
        if (!setting.enabled) {
            work.cancelUniqueWork(WORK_NAME)
            return
        }
        val now = ZonedDateTime.now()
        var next = now.toLocalDate().atTime(setting.minutes / MINUTES_PER_HOUR, setting.minutes % MINUTES_PER_HOUR).atZone(now.zone)
        if (!next.isAfter(now)) next = next.plusDays(1)
        val request = OneTimeWorkRequestBuilder<DigestWorker>()
            .setInitialDelay(Duration.between(now, next).toMillis(), TimeUnit.MILLISECONDS)
            .build()
        work.enqueueUniqueWork(WORK_NAME, ExistingWorkPolicy.REPLACE, request)
    }
}

/** Builds the card at the planned time, shows one notification when it has something in it, and plans the next day. */
class DigestWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val app = applicationContext as? YankApplication ?: return Result.failure()
        try {
            if (app.settingsStore.settings.value.digest.enabled) {
                if (app.syncEngine.isConnected()) app.syncEngine.syncNow()
                val card = app.digest.build(System.currentTimeMillis())
                if (!card.isEmpty) DigestNotifier.show(applicationContext, card)
            }
        } finally {
            DigestScheduler.schedule(applicationContext, app.settingsStore.settings.value.digest)
        }
        return Result.success()
    }
}

/** The one phone notification of the day. */
object DigestNotifier {
    private const val CHANNEL_ID = "yank_digest"
    private const val CHANNEL_NAME = "Daily digest"
    private const val NOTIFICATION_ID = 4001
    private const val REQUEST_OPEN = 4002

    fun show(context: Context, card: DigestCard) {
        if (!NoticeNotifier.canNotify(context)) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_DEFAULT))
        }
        val open = PendingIntent.getActivity(
            context,
            REQUEST_OPEN,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)
                .putExtra(MainActivity.EXTRA_OPEN_DIGEST, true),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val parts = buildList {
            if (card.runs.isNotEmpty()) add("${card.runs.size} finished overnight")
            if (card.todos.isNotEmpty()) add("${card.todos.size} to do")
            if (card.back.isNotEmpty()) add("${card.back.size} to revisit")
            if (card.recent.isNotEmpty()) add("${card.recent.size} saved")
        }
        val built = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_tile_yank)
            .setContentTitle("This morning")
            .setContentText(parts.joinToString(", "))
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        NotificationManagerCompat.from(context).notify(NOTIFICATION_ID, built)
    }
}
