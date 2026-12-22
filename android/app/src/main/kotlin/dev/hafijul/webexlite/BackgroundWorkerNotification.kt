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

    fun show(context: Context) {
        // Status delivery is best effort and cannot affect polling or chat.
        runCatching {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= 26 && manager.getNotificationChannel(CHANNEL) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "Background worker", NotificationManager.IMPORTANCE_LOW)
                        .apply {
                            setSound(null, null)
                            enableVibration(false)
                            setShowBadge(false)
                        }
                )
            }
            if (!manager.areNotificationsEnabled() ||
                (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(
                    context, Manifest.permission.POST_NOTIFICATIONS
                ) != PackageManager.PERMISSION_GRANTED) ||
                (Build.VERSION.SDK_INT >= 26 &&
                    manager.getNotificationChannel(CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE)
            ) return@runCatching

            val preferences = preferences(context)
            if (preferences.getBoolean(DISMISSED, false) ||
                manager.activeNotifications.any { it.tag == CHANNEL && it.id == ID }
            ) return@runCatching

            val enrollment = preferences.getString(ENROLLMENT, null) ?: UUID.randomUUID().toString()
            if (!preferences.edit().putString(ENROLLMENT, enrollment).commit()) return@runCatching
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
                .build()
            manager.notify(CHANNEL, ID, notification)
        }
    }

    fun dismiss(context: Context, enrollment: String) {
        val preferences = preferences(context)
        if (preferences.getString(ENROLLMENT, null) != enrollment) return
        preferences.edit().putBoolean(DISMISSED, true).apply()
        // A registration callback may have refreshed the card while the
        // system's dismissal broadcast was in flight.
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
