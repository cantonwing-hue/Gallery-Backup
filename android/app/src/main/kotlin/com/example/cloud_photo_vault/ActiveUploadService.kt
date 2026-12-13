package com.example.cloud_photo_vault

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder

/**
 * Protects a user-initiated Flutter upload while the user opens other apps
 * or locks the screen. The actual Drive transfer remains in the Flutter
 * engine; this service does not create a second uploader or delete photos.
 * Android can still terminate the process, and Android 15+ limits dataSync.
 */
class ActiveUploadService : Service() {
    companion object {
        const val CHANNEL_ID = "photo_vault_active_upload"
        private const val NOTIFICATION_ID = 7251
        private const val COMPLETION_ID = 7252
        const val ACTION_START = "cloud_photo_vault.START_UPLOAD"
        private var instance: ActiveUploadService? = null

        fun update(done: Int, total: Int, uploaded: Int, destination: String) {
            instance?.showProgress(done, total, uploaded, destination)
        }

        fun finish(context: Context, title: String, details: String) {
            val app = context.applicationContext
            val manager = app.getSystemService(Context.NOTIFICATION_SERVICE)
                    as NotificationManager
            app.stopService(Intent(app, ActiveUploadService::class.java))
            val openApp = PendingIntent.getActivity(
                app, 0, Intent(app, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            // Android 13+ may hide the notification if permission was denied.
            manager.notify(
                COMPLETION_ID,
                Notification.Builder(app, CHANNEL_ID)
                    .setSmallIcon(android.R.drawable.stat_sys_upload_done)
                    .setContentTitle(title.take(70))
                    .setContentText(details.take(140))
                    .setContentIntent(openApp)
                    .setAutoCancel(true)
                    .setOnlyAlertOnce(true)
                    .build()
            )
        }
    }

    private lateinit var notifications: NotificationManager
    private var destinationName = "Google Drive"

    override fun onCreate() {
        super.onCreate()
        notifications = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notifications.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID, "Photo backup progress", NotificationManager.IMPORTANCE_LOW
            ).apply { description = "Visible progress while uploading photos to Drive" }
        )
        instance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != ACTION_START) {
            stopSelf()
            return START_NOT_STICKY
        }
        destinationName = intent.getStringExtra("destination")
            ?.take(90)?.ifBlank { "Google Drive" } ?: "Google Drive"

        // minSdk 30. Android 14+ requires a declared dataSync type/permission.
        startForeground(
            NOTIFICATION_ID, notification(0, 0, 0, destinationName),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        )
        return START_NOT_STICKY
    }

    fun showProgress(done: Int, total: Int, uploaded: Int, destination: String) {
        destinationName = destination.take(90)
        notifications.notify(
            NOTIFICATION_ID,
            notification(done.coerceAtLeast(0), total.coerceAtLeast(0),
                uploaded.coerceAtLeast(0), destinationName)
        )
    }

    private fun notification(done: Int, total: Int, uploaded: Int,
                             destination: String): Notification {
        val openApp = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val description = if (total > 0) {
            "$done / $total checked · $uploaded uploaded · $destination"
        } else {
            "Preparing upload to $destination"
        }
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle("Cloud Photo Vault · Backup running")
            .setContentText(description)
            .setContentIntent(openApp)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setProgress(total, done.coerceAtMost(total), total == 0)
            .build()
    }

    // Android 15+ calls this after the dataSync foreground-service time budget.
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}
