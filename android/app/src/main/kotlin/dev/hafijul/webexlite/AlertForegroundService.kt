package dev.hafijul.webexlite

import android.app.Activity
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.UUID
import java.util.concurrent.TimeUnit

internal class AlertForegroundService : Service() {
    private val tasks = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var promoted = false
    private var activity: NotificationWorkerActivity? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (promoted) return START_NOT_STICKY
        val request = launch
        if (request == null || intent?.getStringExtra("id") != request.id) {
            if (request == null) stopSelf()
            return START_NOT_STICKY
        }
        active = this
        activity = NotificationWorkerActivity(this, "android_foreground", "service")
        if (MessageAlertWork.serviceGate(this) != null) {
            finish("authority_unavailable")
            return START_NOT_STICKY
        }
        val card = promoteCard()
        promoted = card == "submitted"
        Log.i(TAG, "service_promotion=$card")
        if (!promoted) {
            finish("promotion_failed")
            return START_NOT_STICKY
        }

        tasks.launch {
            var nextCardCheck = SystemClock.elapsedRealtime() + CARD_CHECK_INTERVAL_MS
            while (isActive) {
                val blocked = MessageAlertWork.serviceGate(this@AlertForegroundService)
                if (blocked != null) {
                    finish(blocked)
                    break
                }
                val now = SystemClock.elapsedRealtime()
                if (now >= nextCardCheck) {
                    nextCardCheck = now + CARD_CHECK_INTERVAL_MS
                    val outcome = runCatching {
                        if (active === this@AlertForegroundService && promoted &&
                            !BackgroundWorkerNotification.foregroundVisible(this@AlertForegroundService)) {
                            promoteCard()
                        } else null
                    }.getOrDefault("failed")
                    if (outcome != null) Log.i(TAG, "card_restore=$outcome")
                }
                delay(1_000)
            }
        }
        tasks.launch {
            var nextRun = 0L
            var previousAccount: String? = null
            while (isActive) {
                val now = SystemClock.elapsedRealtime()
                val scope = MessageAlertWork.pollingScope(this@AlertForegroundService)
                val account = MessageAlertWork.account(this@AlertForegroundService)
                if (account != previousAccount) {
                    previousAccount = account
                    nextRun = 0L
                }
                if (scope != null && !MessageAlertWork.foreground && !MessageAlertWork.scannerBusy && now >= nextRun &&
                    MessageAlertWork.serviceGate(this@AlertForegroundService) == null &&
                    MessageAlertWork.deferUntil(this@AlertForegroundService) <= System.currentTimeMillis()) {
                    val result = runCatching {
                        MessageAlertWork.scan(this@AlertForegroundService, service = true) { isActive }
                    }
                    if (!isActive) break
                    if (result.isFailure) Log.i(TAG, "service_scan=failed")
                    nextRun = now + TimeUnit.MINUTES.toMillis(15)
                }
                val favoriteDelay = MessageAlertWork.favoritesDelay(this@AlertForegroundService)
                if (scope != null && !MessageAlertWork.foreground && !MessageAlertWork.scannerBusy &&
                    favoriteDelay <= 0 && hasNetwork() &&
                    MessageAlertWork.serviceGate(this@AlertForegroundService) == null) {
                    val result = runCatching {
                        MessageAlertWork.scan(this@AlertForegroundService, service = true, favorites = true) { isActive }
                    }
                    if (!isActive) break
                    if (result.isFailure) Log.i(TAG, "service_scan=failed")
                }
                // Check the persisted deadline so changing the preference can shorten
                // an already running service's wait without starting a new service.
                delay(1_000L)
            }
        }
        return START_NOT_STICKY
    }

    private fun hasNetwork(): Boolean {
        val network = getSystemService(ConnectivityManager::class.java)
        return network.getNetworkCapabilities(network.activeNetwork)
            ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
    }

    private fun promoteCard(): String {
        return BackgroundWorkerNotification.submit(this, foreground = true) { _, notification ->
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(BackgroundWorkerNotification.ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(BackgroundWorkerNotification.ID, notification)
            }
        }
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        finish("platform_timeout")
    }

    private fun finish(reason: String) {
        when (reason) {
            "platform_timeout" -> activity?.end("timeout", "platform_timeout")
            "promotion_failed" -> activity?.end("failure", "promotion_failed")
            "authority_unavailable", "messages_unavailable", "app_blocked",
            "background_blocked", "lease_unavailable", "invalid_identity", "alerts_disabled",
            "authorization_rejected" -> activity?.end("skip", reason)
            else -> activity?.end("complete", "service_stopped")
        }
        release()
        Log.i(TAG, "service_stop=$reason")
        stopSelf()
    }

    private fun release() {
        if (active !== this) return
        MessageAlertWork.revokeScan()
        tasks.cancel()
        if (promoted) stopForeground(STOP_FOREGROUND_REMOVE)
        preferences(this).edit().remove("pid").remove("started").commit()
        active = null
        launch = null
    }

    override fun onDestroy() {
        activity?.end("complete", "service_destroyed")
        release()
        super.onDestroy()
    }

    private data class Launch(val id: String)

    companion object {
        private const val TAG = "WebexLiteAlerts"
        private const val CARD_CHECK_INTERVAL_MS = 5_000L
        private var launch: Launch? = null
        private var active: AlertForegroundService? = null
        internal val ownsPolling get() = launch != null
        internal val cardState get() = when {
            active?.promoted == true -> "active"
            launch != null -> "starting"
            else -> "inactive"
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("webexlite.alert_service", Context.MODE_PRIVATE)

        internal fun request(activity: Activity): String {
            if (!MessageAlertWork.foreground || activity.isFinishing || activity.isDestroyed) return "not_visible"
            MessageAlertWork.serviceGate(activity)?.let { return it }
            if (launch != null) return cardState

            val request = Launch(UUID.randomUUID().toString())
            val wasStopped = backgroundStopped(activity)
            val preferences = preferences(activity)
            if (!preferences.edit().remove("stopped").putInt("pid", Process.myPid())
                    .putLong("started", System.currentTimeMillis()).commit()) return "failed"
            BackgroundWorkerNotification.resetDismissal(activity)
            MessageAlertWork.revokeScan()
            launch = request
            return runCatching {
                ContextCompat.startForegroundService(activity,
                    Intent(activity, AlertForegroundService::class.java).putExtra("id", request.id))
                "starting"
            }.getOrElse {
                launch = null
                preferences.edit().remove("pid").remove("started").putBoolean("stopped", wasStopped).commit()
                "launch_failed"
            }
        }

        internal fun stop(context: Context, reason: String, user: Boolean = false) {
            if (user) preferences(context).edit().putBoolean("stopped", true).commit()
            val service = active
            if (service != null) {
                service.finish(reason)
            } else if (launch != null) {
                launch = null
                preferences(context).edit().remove("pid").remove("started").commit()
                context.stopService(Intent(context, AlertForegroundService::class.java))
            }
        }

        internal fun backgroundStopped(context: Context): Boolean {
            val preferences = preferences(context)
            if (preferences.getBoolean("stopped", false)) return true
            if (launch != null || !preferences.contains("pid")) return false
            val pid = preferences.getInt("pid", 0)
            val started = preferences.getLong("started", 0)
            // An uncleared marker can survive a process kill. Resolve it before
            // WorkManager may use the lease. Missing history fails closed.
            val stopped = if (Build.VERSION.SDK_INT >= 30) {
                runCatching {
                    val manager = context.getSystemService(ActivityManager::class.java)
                    val exit = manager.getHistoricalProcessExitReasons(null, pid, 8)
                        .firstOrNull { it.timestamp >= started }
                    exit == null || exit.reason == ApplicationExitInfo.REASON_USER_REQUESTED ||
                        exit.reason == ApplicationExitInfo.REASON_USER_STOPPED ||
                        exit.reason == ApplicationExitInfo.REASON_UNKNOWN
                }.getOrDefault(true)
            } else false
            preferences.edit().remove("pid").remove("started").putBoolean("stopped", stopped).commit()
            return stopped
        }
    }
}
