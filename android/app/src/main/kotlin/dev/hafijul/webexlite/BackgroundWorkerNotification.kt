package dev.hafijul.webexlite

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import java.util.UUID

internal object BackgroundWorkerNotification {
    const val CHANNEL = "webexlite_background_worker"
    const val ID = 1
    private const val ENROLLMENT = "enrollment"
    private const val DISMISSED = "dismissed"

    private fun preferences(context: Context) =
        context.getSharedPreferences(CHANNEL, Context.MODE_PRIVATE)

    private const val CHANNEL_NAME = "Background Notification"

    fun registerChannel(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val manager = context.getSystemService(NotificationManager::class.java)
        val existing = manager.getNotificationChannel(CHANNEL)
        if (existing?.name == CHANNEL_NAME) return
        val channel = existing ?: NotificationChannel(
            CHANNEL, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW
        ).apply {
            setSound(null, null)
            enableVibration(false)
            setShowBadge(false)
        }
        channel.name = CHANNEL_NAME
        manager.createNotificationChannel(channel)
    }

    fun needsRuntimePermission(context: Context) =
        Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(
            context, Manifest.permission.POST_NOTIFICATIONS
        ) != PackageManager.PERMISSION_GRANTED

    fun appAllowed(context: Context) = !needsRuntimePermission(context) &&
        context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()

    fun channelAllowed(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 26) return true
        val manager = context.getSystemService(NotificationManager::class.java)
        val channel = manager.getNotificationChannel(CHANNEL) ?: return false
        return MessageAlertWork.channelAllowed(manager, channel)
    }

    fun foregroundVisible(context: Context): Boolean =
        context.getSystemService(NotificationManager::class.java).activeNotifications.any {
            it.id == ID && it.tag == null &&
                (Build.VERSION.SDK_INT < 26 || it.notification.channelId == CHANNEL)
        }

    fun resetDismissal(context: Context) {
        preferences(context).edit().remove(DISMISSED).remove(ENROLLMENT).apply()
    }

    fun show(context: Context): String = submit(context) { manager, notification ->
        manager.notify(CHANNEL, ID, notification)
    }

    internal fun submit(
        context: Context,
        foreground: Boolean = false,
        notify: (NotificationManager, android.app.Notification) -> Unit
    ): String {
        // Status delivery is best effort and cannot affect polling or chat.
        return runCatching {
            val manager = context.getSystemService(NotificationManager::class.java)
            registerChannel(context)
            if (!appAllowed(context)) return@runCatching "app_blocked"
            if (!channelAllowed(context)) return@runCatching "background_blocked"

            val preferences = preferences(context)
            if (preferences.getBoolean(DISMISSED, false)) return@runCatching "dismissed"
            if (!foreground && manager.activeNotifications.any { it.tag == CHANNEL && it.id == ID }) {
                return@runCatching "already_visible"
            }

            val enrollment = preferences.getString(ENROLLMENT, null).takeUnless { foreground }
                ?: UUID.randomUUID().toString()
            if (!preferences.edit().putString(ENROLLMENT, enrollment).commit()) return@runCatching "failed"
            val dismissal = PendingIntent.getBroadcast(
                context, 0, Intent(context, BackgroundWorkerDismissalReceiver::class.java)
                    .setData(Uri.fromParts("webexlite-status", enrollment, null)),
                PendingIntent.FLAG_IMMUTABLE
            )
            val notification = NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.res_notification_icon)
                .setContentTitle("WebexLite Notification")
                .setContentText("Background message checks are enabled.")
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setShowWhen(false)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setDeleteIntent(dismissal)
                .setForegroundServiceBehavior(if (foreground) NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE
                    else NotificationCompat.FOREGROUND_SERVICE_DEFAULT)
                .build()
            if (foreground) manager.cancel(CHANNEL, ID)
            notify(manager, notification)
            "submitted"
        }.getOrDefault("failed")
    }

    fun dismiss(context: Context, enrollment: String) {
        val preferences = preferences(context)
        if (preferences.getString(ENROLLMENT, null) != enrollment) return
        if (AlertForegroundService.ownsPolling) {
            android.util.Log.i("WebexLiteAlerts", "card_swiped")
            return
        }
        preferences.edit().putBoolean(DISMISSED, true).apply()
        hide(context)
    }

    fun hide(context: Context, revoke: Boolean = false) {
        runCatching {
            if (revoke) preferences(context).edit().clear().apply()
            context.getSystemService(NotificationManager::class.java).cancel(CHANNEL, ID)
        }
    }
}

class BackgroundWorkerDismissalReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val enrollment = intent.data?.schemeSpecificPart ?: return
        BackgroundWorkerNotification.dismiss(context, enrollment)
    }
}
