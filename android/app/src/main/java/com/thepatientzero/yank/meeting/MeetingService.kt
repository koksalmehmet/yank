// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.meeting

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.thepatientzero.yank.MainActivity
import com.thepatientzero.yank.R
import com.thepatientzero.yank.YankApplication
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/**
 * Keeps Yank running while a meeting is recorded and written down, with a notification that says so and a Stop button. It
 * holds no work of its own: [MeetingRecorder] does the recording, and this service stops itself when that is over.
 */
class MeetingService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val app: YankApplication get() = application as YankApplication

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            app.meetings.stop()
            return START_NOT_STICKY
        }
        ensureChannel()
        ServiceCompat.startForeground(
            this,
            NOTIFICATION_ID,
            build(app.meetings.state.value),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
        )
        scope.launch {
            app.meetings.state.collect { state ->
                when (state) {
                    is MeetingState.Recording, is MeetingState.Processing -> notify(state)
                    else -> {
                        ServiceCompat.stopForeground(this@MeetingService, ServiceCompat.STOP_FOREGROUND_REMOVE)
                        stopSelf()
                    }
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    private fun notify(state: MeetingState) {
        (getSystemService(NOTIFICATION_SERVICE) as NotificationManager).notify(NOTIFICATION_ID, build(state))
    }

    private fun build(state: MeetingState): Notification {
        val open = PendingIntent.getActivity(
            this,
            REQUEST_OPEN,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_tile_yank)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
        when (state) {
            is MeetingState.Recording -> {
                val stop = PendingIntent.getService(
                    this,
                    REQUEST_STOP,
                    Intent(this, MeetingService::class.java).setAction(ACTION_STOP),
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                builder.setContentTitle("Recording ${state.name}")
                    .setContentText("The audio stays on this phone.")
                    .setUsesChronometer(true)
                    .setWhen(state.startedAtMs)
                    .addAction(0, "Stop", stop)
            }
            is MeetingState.Processing -> builder.setContentTitle("Writing down ${state.name}")
                .setProgress(PROGRESS_MAX, (state.progress * PROGRESS_MAX).roundToInt(), false)
            else -> builder.setContentTitle("Yank")
        }
        return builder.build()
    }

    private fun ensureChannel() {
        val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW))
    }

    private companion object {
        const val CHANNEL_ID = "yank_meetings"
        const val CHANNEL_NAME = "Meeting recording"
        const val NOTIFICATION_ID = 3001
        const val REQUEST_OPEN = 3002
        const val REQUEST_STOP = 3003
        const val ACTION_STOP = "com.thepatientzero.yank.STOP_MEETING"
        const val PROGRESS_MAX = 100
    }
}
