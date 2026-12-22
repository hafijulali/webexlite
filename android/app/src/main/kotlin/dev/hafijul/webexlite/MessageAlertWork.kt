package dev.hafijul.webexlite

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.PeriodicWorkRequest
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit

class MessageAlertWork(context: Context, parameters: WorkerParameters) :
    CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = withContext(Dispatchers.Main.immediate) {
        Log.i(LOG_TAG, "worker_entry")
        val store = store(applicationContext)
        if (store.getBoolean("startupSuspended", false) && store.contains("account")) {
            Log.i(LOG_TAG, "retry=startup_suspended")
            return@withContext Result.retry()
        }
        val scope = store.getString("scope", null)
        val expiry = store.getLong("expiry", 0)
        val skip = when {
            scope == null -> "no_scope"
            System.currentTimeMillis() >= expiry -> "lease_expired"
            channelId(applicationContext) == null -> "channel_unavailable"
            foreground -> "foreground"
            else -> null
        }
        if (skip != null) {
            Log.i(LOG_TAG, "skip=$skip")
            if (skip != "foreground") BackgroundWorkerNotification.hide(applicationContext)
            return@withContext Result.success()
        }

        val outcome = CompletableDeferred<Boolean>()
        val engine = FlutterEngine(applicationContext, null, false)
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        val invalidateRun = { channel.invokeMethod("invalidate", null) }
        invalidateActiveRun = invalidateRun
        try {
            engine.plugins.add(FlutterSecureStoragePlugin())
            channel.setMethodCallHandler { call, reply ->
                val resolved = channelId(applicationContext)
                val valid = scope == store.getString("scope", null) &&
                    System.currentTimeMillis() < expiry && resolved != null &&
                    !foreground && !isStopped
                when (call.method) {
                    "start" -> reply.success(if (valid) mapOf(
                        "scope" to scope,
                        "cursor" to store.getString("cursor", null),
                        "since" to store.getLong("since", 0),
                        "defer" to store.getLong("defer", 0),
                        "lastCompleted" to store.getLong("lastCompleted", 0)
                    ) else null)
                    "valid" -> reply.success(valid)
                    "checkpoint" -> {
                        if (!valid) {
                            reply.success(false)
                        } else {
                            val cursor = call.argument<String>("cursor")
                            val since = call.argument<Number>("since")!!.toLong()
                            val edit = store.edit().putString("cursor", cursor).putLong("since", since)
                            if (cursor == null && store.getString("cursor", null) != null &&
                                since > store.getLong("since", 0)
                            ) edit.putLong("lastCompleted", System.currentTimeMillis())
                            reply.success(edit.commit())
                        }
                    }
                    "defer" -> {
                        reply.success(valid && store.edit()
                            .putLong("defer", (call.arguments as Number).toLong()).commit())
                    }
                    "post" -> {
                        val fields = call.arguments<Map<String, String>>()!!
                        reply.success(if (valid) post(applicationContext, store, fields, resolved,
                            authorized = {
                                scope == store.getString("scope", null) &&
                                    System.currentTimeMillis() < expiry && !foreground && !isStopped &&
                                    channelId(applicationContext) == resolved
                            }) else null)
                    }
                    "diagnostic" -> {
                        Log.i(LOG_TAG, call.arguments as String)
                        reply.success(null)
                    }
                    "finish" -> {
                        reply.success(null)
                        outcome.complete(call.arguments == true)
                    }
                    else -> reply.notImplemented()
                }
            }
            val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(bundle, "messageAlertWorker")
            )
            val completed = withTimeoutOrNull(150_000) { outcome.await() }
            if (completed == true && !store.getBoolean("startupSuspended", false)) {
                Result.success()
            } else {
                val reason = when {
                    store.getBoolean("startupSuspended", false) -> "startup_suspended"
                    completed == null -> "worker_timeout"
                    else -> "worker_result"
                }
                Log.i(LOG_TAG, "retry=$reason")
                Result.retry()
            }
        } finally {
            withContext(NonCancellable) {
                if (invalidateActiveRun === invalidateRun) invalidateActiveRun = null
                channel.setMethodCallHandler(null)
                engine.destroy()
            }
        }
    }

    companion object {
        private const val LOG_TAG = "WebexLiteAlerts"
        private const val CHANNEL = "webexlite/message_alert_work"
        internal const val JOB = "webexlite.active_message_alerts"
        private const val TAP = "dev.hafijul.webexlite.MESSAGE_ALERT"
        private const val CHANNEL_ID = "basic_channel"
        private var pendingScope: String? = null
        private var invalidateActiveRun: (() -> Unit)? = null
        internal var foreground = false
            set(value) {
                field = value
                if (value) invalidateActiveRun?.invoke()
            }
        private val tapKeys = listOf("version", "roomId", "accountUid", "notificationEpoch", "eventId")

        private fun store(context: Context) = context.getSharedPreferences(JOB, Context.MODE_PRIVATE)

        internal fun channelId(context: Context): String? {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (!manager.areNotificationsEnabled()) return null
            if (android.os.Build.VERSION.SDK_INT < 26) return CHANNEL_ID

            // AndroidAwnCore 0.10.0 ChannelManager.getAndroidChannel resolves
            // the literal key first, then the first matching suffixed key.
            // Resolve before checking importance so a blocked match stays blocked.
            val channel = manager.getNotificationChannel(CHANNEL_ID)
                ?: manager.notificationChannels.firstOrNull { it.id.startsWith("${CHANNEL_ID}_") }
                ?: return null
            if (channel.importance == NotificationManager.IMPORTANCE_NONE) return null
            if (android.os.Build.VERSION.SDK_INT >= 28 &&
                channel.group?.let { manager.getNotificationChannelGroup(it)?.isBlocked } == true) {
                return null
            }
            return channel.id
        }

        internal fun suspendStartup(context: Context): Boolean {
            pendingScope = null
            val committed = store(context).edit().putBoolean("startupSuspended", true)
                .remove("scope").remove("expiry").commit()
            invalidateActiveRun?.invoke()
            BackgroundWorkerNotification.hide(context)
            return committed
        }

        internal fun prepareStartup(context: Context, accountKey: String?): Boolean {
            if (accountKey != null && store(context).getString("account", null) == accountKey) {
                return suspendStartup(context)
            }
            invalidate(context)
            return false
        }

        fun invalidate(context: Context) {
            pendingScope = null
            invalidateActiveRun?.invoke()
            store(context).edit().remove("startupSuspended").remove("scope").remove("expiry")
                .remove("account").remove("cursor").remove("since").remove("defer")
                .remove("lastCompleted").commit()
            runCatching { WorkManager.getInstance(context).cancelUniqueWork(JOB) }
            runCatching { cancelPosted(context) }
            BackgroundWorkerNotification.hide(context, revoke = true)
        }

        fun takeTap(activity: MainActivity): Map<String, String>? {
            return takeTap(activity, activity.intent ?: return null)
        }

        internal fun takeTap(context: Context, intent: Intent): Map<String, String>? {
            if (intent.action != TAP) return null
            intent.action = null
            val target = tapKeys.associateWith { intent.getStringExtra(it) ?: return null }
            val store = store(context)
            val event = "tap." + target.getValue("eventId")
            val issued = store.getString(event, null)?.substringAfter(':') ?: return null
            if (issued != target.getValue("roomId") + "/" + target.getValue("accountUid") +
                "/" + target.getValue("notificationEpoch")) return null
            store.edit().remove(event).commit()
            return target
        }

        internal fun request(): PeriodicWorkRequest =
            PeriodicWorkRequestBuilder<MessageAlertWork>(15, TimeUnit.MINUTES)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setInitialDelay(15, TimeUnit.MINUTES)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 1, TimeUnit.MINUTES)
                .build()

        internal fun enqueue(jobs: WorkManager) =
            jobs.enqueueUniquePeriodicWork(JOB, ExistingPeriodicWorkPolicy.KEEP, request())

        fun uiChannel(activity: MainActivity, engine: FlutterEngine): MethodChannel {
            val store = store(activity)
            return MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also { channel ->
                channel.setMethodCallHandler { call, reply ->
                    when (call.method) {
                        "prepareStartup" -> {
                            reply.success(prepareStartup(activity, call.arguments as String?))
                        }
                        "activate" -> {
                            val key = call.arguments as String
                            val previous = store.getString("account", null)
                            // Each publication invalidates a running worker's snapshot.
                            val scope = UUID.randomUUID().toString()
                            invalidateActiveRun?.invoke()
                            val edit = store.edit().remove("scope").remove("expiry")
                            if (key != previous) {
                                cancelPosted(activity)
                                BackgroundWorkerNotification.hide(activity, revoke = true)
                                edit.putString("account", key).putLong("since", System.currentTimeMillis())
                                    .remove("cursor").remove("defer").remove("lastCompleted")
                            }
                            pendingScope = if (edit.commit()) scope else null
                            reply.success(pendingScope)
                        }
                        "schedule" -> {
                            val scope = call.argument<String>("scope")!!
                            val expiry = call.argument<Number>("expiry")!!.toLong()
                            if (pendingScope != scope) {
                                reply.success(false)
                                return@setMethodCallHandler
                            }
                            pendingScope = null
                            if (!store.edit().remove("startupSuspended")
                                    .putString("scope", scope).putLong("expiry", expiry).commit()) {
                                reply.success(false)
                            } else {
                                val operation = runCatching {
                                    enqueue(WorkManager.getInstance(activity)).result
                                }.getOrNull()
                                if (operation == null) {
                                    store.edit().remove("scope").commit()
                                    BackgroundWorkerNotification.hide(activity)
                                    reply.success(false)
                                    return@setMethodCallHandler
                                }
                                operation.addListener({
                                    try {
                                        operation.get()
                                        Log.i(LOG_TAG, "schedule_registered")
                                        if (store.getString("scope", null) == scope) {
                                            if (System.currentTimeMillis() < expiry && channelId(activity) != null) {
                                                BackgroundWorkerNotification.show(activity)
                                            } else {
                                                BackgroundWorkerNotification.hide(activity)
                                            }
                                        }
                                        reply.success(true)
                                    } catch (_: Exception) {
                                        if (store.getString("scope", null) == scope) {
                                            store.edit().remove("scope").commit()
                                            BackgroundWorkerNotification.hide(activity)
                                        }
                                        reply.success(false)
                                    }
                                }, ContextCompat.getMainExecutor(activity))
                            }
                        }
                        "pause", "disable" -> {
                            if (call.method == "pause" && call.arguments == true) {
                                reply.success(suspendStartup(activity))
                                return@setMethodCallHandler
                            }
                            pendingScope = null
                            invalidateActiveRun?.invoke()
                            val edit = store.edit().remove("scope").remove("expiry")
                            if (call.method == "disable") {
                                edit.remove("startupSuspended").remove("account").remove("cursor").remove("since")
                                    .remove("defer").remove("lastCompleted")
                                runCatching { WorkManager.getInstance(activity).cancelUniqueWork(JOB) }
                                runCatching { cancelPosted(activity) }
                                BackgroundWorkerNotification.hide(activity, revoke = true)
                            }
                            reply.success(edit.commit())
                        }
                        "reserve" -> {
                            val key = deliveryKey(call.arguments as String)
                            reply.success(if (channelId(activity) == null) -1 else reserve(store, key))
                        }
                        "rememberVisible" -> {
                            reserve(store, deliveryKey(call.arguments as String))
                            reply.success(null)
                        }
                        "clearDisplayedChat" -> {
                            runCatching { clearDisplayedChat(activity) }
                            reply.success(null)
                        }
                        "initialTap" -> reply.success(takeTap(activity))
                        else -> reply.notImplemented()
                    }
                }
            }
        }

        internal fun deliveryKey(key: String): String = "sent." +
            MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
                .joinToString("") { "%02x".format(it) }

        // A committed reservation is final even if the caller dies before
        // posting. The tray cannot distinguish a dismissed alert from one that
        // never reached Android. Retrying either would risk a repeat alert.
        internal fun reserve(store: android.content.SharedPreferences, key: String,
                             tapRecord: Pair<String, String>? = null): Int {
            if (store.contains(key)) return 0
            val now = System.currentTimeMillis()
            val editor = store.edit().putLong(key, now)
            tapRecord?.let { editor.putString(it.first, it.second) }
            store.all.entries.filter { it.key.startsWith("tap.") }
                .filter { now - ((it.value as String).substringBefore(':').toLongOrNull() ?: 0) >
                    TimeUnit.DAYS.toMillis(14) }
                .forEach { editor.remove(it.key) }
            val safeBefore = minOf(now - TimeUnit.DAYS.toMillis(14), store.getLong("since", now))
            store.all.entries
                .filter { it.key.startsWith("sent.") && (it.value as Long) < safeBefore }
                .forEach { editor.remove(it.key) }
            return if (editor.commit()) notificationId(key) else -1
        }

        private fun notificationId(key: String): Int =
            (key.substring(5, 13).toLong(16).toInt() and 0x1fffffff) + 1

        internal fun clearDisplayedChat(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.activeNotifications.filter {
                it.tag?.startsWith("sent.") == true ||
                    (android.os.Build.VERSION.SDK_INT >= 26 &&
                        it.notification.channelId?.let { channel ->
                            channel == CHANNEL_ID || channel.startsWith("${CHANNEL_ID}_")
                        } == true)
            }.forEach { manager.cancel(it.tag, it.id) }
        }

        private fun cancelPosted(context: Context) {
            val store = store(context)
            val edit = store.edit()
            store.all.keys.filter { it.startsWith("tap.") }.forEach { edit.remove(it) }
            edit.commit()
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.activeNotifications.filter { it.tag?.startsWith("sent.") == true }
                .forEach { manager.cancel(it.tag, it.id) }
        }

        internal fun post(
            context: Context,
            store: android.content.SharedPreferences,
            fields: Map<String, String>,
            channel: String,
            authorized: () -> Boolean = { true },
            notify: (String, Int, android.app.Notification) -> Unit =
                context.getSystemService(NotificationManager::class.java)::notify
        ): String? {
            val key = deliveryKey(fields.getValue("delivery"))
            if (store.contains(key)) return "seen"
            val intent = Intent(context, MainActivity::class.java).setAction(TAP)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .setData(android.net.Uri.parse("webexlite-alert://" + fields.getValue("eventId")))
            tapKeys.forEach { intent.putExtra(it, fields.getValue(it)) }
            val tap = PendingIntent.getActivity(context, 0, intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            val issued = fields.getValue("roomId") + "/" + fields.getValue("accountUid") +
                "/" + fields.getValue("notificationEpoch")
            val notification = NotificationCompat.Builder(context, channel)
                .setSmallIcon(R.drawable.res_notification_icon)
                .setContentTitle("WebexLite")
                .setContentText("New message")
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .setContentIntent(tap)
                .build()
            val id = reserve(store, key, "tap." + fields.getValue("eventId") to
                "${System.currentTimeMillis()}:$issued")
            if (id <= 0) return if (id == 0) "seen" else null
            if (!authorized()) return null
            notify(key, id, notification)
            return "posted"
        }
    }
}
