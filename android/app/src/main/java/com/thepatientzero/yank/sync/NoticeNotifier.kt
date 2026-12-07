// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.thepatientzero.yank.MainActivity
import com.thepatientzero.yank.R
import com.thepatientzero.yank.data.NoticeEntity

/**
 * Shows a notice from another device on this phone. Android has no push channel for Yank, so a notice appears when the app
 * next syncs. It is shown only while it has not run out.
 */
object NoticeNotifier {
    const val CHANNEL_ID = "yank_notices"
    private const val CHANNEL_NAME = "Notices from your devices"
    private const val REQUEST_CODE_OPEN = 2001

    /** Whether Yank may put a notification on the screen now. */
    fun canNotify(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    /** True when the notice was shown. False when notifications are off; the notice waits until they are on or it runs out. */
    fun show(context: Context, notice: NoticeEntity): Boolean {
        if (!canNotify(context)) return false
        val title = notice.title?.takeIf { it.isNotBlank() } ?: return true
        ensureChannel(context)
        val open = PendingIntent.getActivity(
            context,
            REQUEST_CODE_OPEN,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val built = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_tile_yank)
            .setContentTitle(title)
            .setContentText(notice.body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(notice.body))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setTimeoutAfter(maxOf(notice.effectiveExpiresMs() - System.currentTimeMillis(), 1L))
            .build()
        NotificationManagerCompat.from(context).notify(notice.id.hashCode(), built)
        return true
    }

    private fun ensureChannel(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_DEFAULT),
        )
    }
}
