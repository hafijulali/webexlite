package dev.hafijul.webexlite

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat

internal class NotificationEnable(
    private val activity: Activity,
    private val report: (Map<String, String>) -> Unit = {}
) {
    private var startWhenVisible = false
    private var waitingForSettings = false

    fun cancelLaunch() {
        startWhenVisible = false
        waitingForSettings = false
    }

    fun resume() {
        if (!startWhenVisible || !MessageAlertWork.foreground) return
        startWhenVisible = false
        if (!AlertForegroundService.backgroundStopped(activity)) {
            reportResult("service", "ready", AlertForegroundService.request(activity))
        }
    }

    private var pending: ((String) -> Unit)? = null

    // Only the plugin should create Messages, and only when neither its literal
    // channel nor an upgraded channel exists.
    fun prepareChannels(): Boolean {
        BackgroundWorkerNotification.registerChannel(activity)
        return Build.VERSION.SDK_INT >= 26 && MessageAlertWork.resolvedMessagesChannel(activity) == null
    }

    fun enable(reply: (String) -> Unit) {
        if (pending != null) {
            reply("notRequested")
            return
        }
        cancelLaunch()
        if (BackgroundWorkerNotification.needsRuntimePermission(activity)) {
            pending = reply
            if (runCatching {
                ActivityCompat.requestPermissions(
                    activity, arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION
                )
            }.isFailure) {
                pending = null
                cancelLaunch()
                reportResult("enable", "permission_request_failed")
                reply("unsupported")
            }
        } else {
            reply(check(openSettings = true))
        }
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != PERMISSION) return false
        val reply = pending ?: return true
        pending = null
        if (grantResults.isEmpty()) {
            cancelLaunch()
            reportResult("enable", "permission_dismissed")
            reply("notRequested")
        } else {
            reply(check(openSettings = !ActivityCompat.shouldShowRequestPermissionRationale(
                activity, Manifest.permission.POST_NOTIFICATIONS
            )))
        }
        return true
    }

    fun onSettingsResult(requestCode: Int): Boolean {
        if (requestCode != NOTIFICATION_SETTINGS) return false
        if (!waitingForSettings) return true
        waitingForSettings = false
        check(openSettings = false, event = "settings_return")
        return true
    }

    private fun reportResult(event: String, outcome: String, card: String = "not_checked") {
        val states = runCatching { MessageAlertWork.notificationStates(activity) }
            .getOrDefault(emptyMap())
        Log.i("WebexLiteAlerts", "$event=$outcome card=$card " +
            states.entries.joinToString(" ") { "${it.key}=${it.value}" })
        report(states + mapOf("event" to event, "result" to outcome, "card" to card))
    }

    private fun check(openSettings: Boolean, event: String = "enable"): String {
        val messages = MessageAlertWork.resolvedMessagesChannel(activity)
        val appAllowed = BackgroundWorkerNotification.appAllowed(activity)
        val outcome = when {
            !appAllowed -> "app_blocked"
            Build.VERSION.SDK_INT < 26 -> "ready"
            messages == null -> "messages_missing"
            MessageAlertWork.channelId(activity) == null -> "messages_blocked"
            !BackgroundWorkerNotification.channelAllowed(activity) -> "background_blocked"
            else -> "ready"
        }
        val needsSettings = outcome in setOf("app_blocked", "messages_blocked", "background_blocked")
        var opened = outcome
        if (openSettings && needsSettings) {
            val channel = when (outcome) {
                "messages_blocked" -> messages?.id
                "background_blocked" -> BackgroundWorkerNotification.CHANNEL
                else -> null
            }
            val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", activity.packageName, null))
            val intent = if (Build.VERSION.SDK_INT < 26) details else {
                if (channel == null) Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                else Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_CHANNEL_ID, channel)
            }.putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
            waitingForSettings = true
            if (runCatching { activity.startActivityForResult(intent, NOTIFICATION_SETTINGS) }.isFailure) {
                if (intent === details || runCatching {
                    activity.startActivityForResult(details, NOTIFICATION_SETTINGS)
                }.isFailure) opened = "settings_unavailable"
            }
        }
        val card = if (outcome == "ready") {
            MessageAlertWork.registerPolling(activity) { job ->
                reportResult("registration", job, AlertForegroundService.cardState)
            }
            AlertForegroundService.request(activity).also {
                startWhenVisible = it == "not_visible" || it == "launch_failed"
                reportResult("service", "ready", it)
            }
        } else {
            if (!waitingForSettings || opened == "settings_unavailable") cancelLaunch()
            AlertForegroundService.cardState
        }
        reportResult(event, opened, card)
        return when {
            outcome == "ready" -> "granted"
            needsSettings -> "denied"
            else -> "unsupported"
        }
    }

    private companion object {
        const val PERMISSION = 4517
        const val NOTIFICATION_SETTINGS = 4518
    }
}
