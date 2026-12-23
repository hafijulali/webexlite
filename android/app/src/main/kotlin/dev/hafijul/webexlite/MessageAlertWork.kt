package dev.hafijul.webexlite

import android.app.NotificationChannel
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
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.TimeUnit

class MessageAlertWork(context: Context, parameters: WorkerParameters) :
    CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = withContext(Dispatchers.Main.immediate) {
        Log.i(LOG_TAG, "worker_entry")
        val alerts = scan(applicationContext, service = false) { !isStopped }
        if (isStopped || alerts != Result.success()) return@withContext alerts
        if (favoritesDelay(applicationContext) > 0) return@withContext alerts
        scan(applicationContext, service = false, favorites = true) { !isStopped }

    }

    companion object {
        internal suspend fun scan(
            context: Context, service: Boolean, favorites: Boolean = false, running: () -> Boolean
        ): Result {
            val activity = NotificationWorkerActivity(
                context,
                if (service) "android_service_scan" else "android_workmanager",
                if (service) "service" else "scheduler"
            )
            try {
                return scanWithActivity(context, service, favorites, running, activity)
            } catch (error: kotlinx.coroutines.CancellationException) {
                activity.end("skip", "interrupted")
                throw error
            } catch (error: Exception) {
                activity.end("failure", "engine_failed")
                throw error
            }
        }

        private suspend fun scanWithActivity(
            context: Context, service: Boolean, favorites: Boolean, running: () -> Boolean,
            activity: NotificationWorkerActivity
        ): Result {
            val store = store(context)
            if (store.getBoolean("startupSuspended", false) && store.contains("account")) {
                activity.end("retry", "startup_suspended")
                Log.i(LOG_TAG, "retry=startup_suspended")
                return Result.retry()
            }
            val scope = store.getString("scope", null)
            val expiry = store.getLong("expiry", 0)
            val skip = when {
                AlertForegroundService.backgroundStopped(context) -> "user_stopped"
                service != AlertForegroundService.ownsPolling -> "other_owner"
                scanJob != null -> "scan_busy"
                scope == null -> if (store.contains("account")) "no_scope" else "account_unavailable"
                scope == store.getString("rejectedScope", null) -> "lease_rejected"
                System.currentTimeMillis() >= expiry -> "lease_expired"
                channelId(context) == null ->
                    if (BackgroundWorkerNotification.appAllowed(context)) {
                        "messages_unavailable"
                    } else "app_blocked"
                pollingRegistered(context) && !BackgroundWorkerNotification.channelAllowed(context) ->
                    "background_blocked"
                foreground -> "foreground"
                else -> null
            }
            if (skip != null) {
                activity.end(if (skip == "scan_busy") "retry" else "skip", skip)
                Log.i(LOG_TAG, "skip=$skip")
                if (skip == "scan_busy") return Result.retry()
                return Result.success()
            }

            if (favorites && (favoritesDelay(context) > 0 || !store.edit()
                    .putLong("favoritesAttempt", System.currentTimeMillis()).commit())) {
                activity.end("skip", "poll_interval")
                return Result.success()
            }
            val cursorKey = if (favorites) "favoritesCursor" else "cursor"
            val sinceKey = if (favorites) "favoritesSince" else "since"
            val completedKey = if (favorites) "favoritesCompleted" else "lastCompleted"
            val outcome = CompletableDeferred<Boolean>()
            var activityResult: String? = null
            val engine = FlutterEngine(context, null, false)
            val job = currentCoroutineContext()[Job]
            scanJob = job
            var revoked = false
            fun authorized() = !revoked && running() && !foreground &&
                service == AlertForegroundService.ownsPolling &&
                (!(service || pollingRegistered(context)) || BackgroundWorkerNotification.channelAllowed(context)) &&
                scope == store.getString("scope", null) && System.currentTimeMillis() < expiry
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            val invalidateRun = {
                revoked = true
                runCatching { channel.invokeMethod("invalidate", null) }
                Unit
            }
            invalidateActiveRun = invalidateRun
            try {
                engine.plugins.add(FlutterSecureStoragePlugin())
                channel.setMethodCallHandler { call, reply ->
                    val resolved = channelId(context)
                    val valid = authorized() && resolved != null
                    when (call.method) {
                        "start" -> reply.success(if (valid) mapOf(
                            "scope" to scope,
                            "favorites" to favorites,
                            "cursor" to store.getString(cursorKey, null),
                            "since" to store.getLong(sinceKey, if (favorites) System.currentTimeMillis() else 0),
                            "defer" to store.getLong("defer", 0),
                            "lastCompleted" to store.getLong(completedKey, 0)
                        ) else null)
                        "valid" -> reply.success(valid)
                        "checkpoint" -> {
                            if (!valid) {
                                reply.success(false)
                            } else {
                                val cursor = call.argument<String>("cursor")
                                val since = call.argument<Number>("since")!!.toLong()
                                val edit = store.edit().putString(cursorKey, cursor).putLong(sinceKey, since)
                                if (cursor == null && store.getString(cursorKey, null) != null &&
                                    since > store.getLong(sinceKey, 0)
                                ) edit.putLong(completedKey, System.currentTimeMillis())
                                reply.success(edit.commit())
                            }
                        }
                        "defer" -> {
                            reply.success(valid && store.edit()
                                .putLong("defer", maxOf(deferUntil(context), (call.arguments as Number).toLong())).commit())
                        }
                        "post" -> {
                            val fields = call.arguments<Map<String, String>>()!!
                            val posted = if (valid) post(context, store, fields, resolved,
                                authorized = {
                                    authorized() && channelId(context) == resolved
                                }) else null
                            val submission = when (posted) {
                                "posted" -> "submitted"
                                "seen" -> "deduplicated"
                                else -> "not_submitted"
                            }
                            Log.i(LOG_TAG, "messages=$submission")
                            reply.success(posted)
                        }
                        "diagnostic" -> {
                            val record = call.arguments as String
                            Log.i(LOG_TAG, record)
                            reply.success(null)
                            if (valid && record in terminalAuthorityDiagnostics) {
                                store.edit().putString("rejectedScope", scope).commit()
                                if (service) AlertForegroundService.stop(context, record.substringAfter('='))
                            }
                        }
                        "activity" -> {
                            val record = call.arguments as? String
                            if (record in NotificationWorkerActivity.scanResults) activityResult = record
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
                val suspended = store.getBoolean("startupSuspended", false)
                val record = when {
                    suspended -> "retry:startup_suspended"
                    completed == null -> "timeout:worker_timeout"
                    else -> activityResult ?: if (completed) "complete:worker_result" else "retry:worker_result"
                }
                activity.end(record.substringBefore(':'), record.substringAfter(':'))
                return if (completed == true && !suspended) {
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
                    try { engine.destroy() } finally { if (scanJob === job) scanJob = null }
                }
            }
        }

        private const val LOG_TAG = "WebexLiteAlerts"
        private const val CHANNEL = "webexlite/message_alert_work"
        internal const val JOB = "webexlite.active_message_alerts"
        private const val TAP = "dev.hafijul.webexlite.MESSAGE_ALERT"
        private const val CHANNEL_ID = "basic_channel"
        private val terminalAuthorityDiagnostics = setOf(
            "scan=authorization_rejected", "skip=lease_unavailable", "skip=invalid_identity"
        )
        private var scanJob: Job? = null
        internal val scannerBusy get() = scanJob != null
        internal fun revokeScan() { invalidateActiveRun?.invoke() }

        internal fun account(context: Context): String? = store(context).getString("account", null)
        internal fun pollingScope(context: Context): String? {
            val store = store(context)
            val scope = store.getString("scope", null)
            return scope.takeIf { cardGate(context, it) == null }
        }
        internal fun deferUntil(context: Context): Long = store(context).getLong("defer", 0)

        internal fun favoritesDelay(context: Context, now: Long = System.currentTimeMillis()): Long {
            val state = store(context)
            val seconds = state.getInt("favoritesSeconds", 0)
            if (seconds <= 0 || foreground || AlertForegroundService.backgroundStopped(context) ||
                pollingScope(context) == null ||
                state.getLong("expiry", 0) <= now) return Long.MAX_VALUE
            return maxOf(
                state.getLong("favoritesAttempt", 0) + seconds * 1000L,
                deferUntil(context)
            ) - now
        }

        private fun clearFavorites(edit: android.content.SharedPreferences.Editor) = edit
            .remove("favoritesSeconds").remove("favoritesSince").remove("favoritesCursor")
            .remove("favoritesAttempt").remove("favoritesCompleted")


        private var pendingScope: String? = null
        private var invalidateActiveRun: (() -> Unit)? = null
        internal var foreground = false
            set(value) {
                field = value
                if (value) invalidateActiveRun?.invoke()
            }
        private val tapKeys = listOf("version", "roomId", "accountUid", "notificationEpoch", "eventId")

        private fun store(context: Context) = context.getSharedPreferences(JOB, Context.MODE_PRIVATE)

        internal fun resolvedMessagesChannel(context: Context): NotificationChannel? {
            if (android.os.Build.VERSION.SDK_INT < 26) return null
            val manager = context.getSystemService(NotificationManager::class.java)
            // AndroidAwnCore resolves the literal key before a suffixed match.
            return manager.getNotificationChannel(CHANNEL_ID)
                ?: manager.notificationChannels.firstOrNull { it.id.startsWith("${CHANNEL_ID}_") }
        }

        internal fun channelAllowed(manager: NotificationManager, channel: NotificationChannel) =
            channel.importance != NotificationManager.IMPORTANCE_NONE &&
                (android.os.Build.VERSION.SDK_INT < 28 ||
                    channel.group?.let { manager.getNotificationChannelGroup(it)?.isBlocked } != true)

        internal fun channelId(context: Context): String? {
            val manager = context.getSystemService(NotificationManager::class.java)
            if (!manager.areNotificationsEnabled()) return null
            if (android.os.Build.VERSION.SDK_INT < 26) return CHANNEL_ID
            val channel = resolvedMessagesChannel(context) ?: return null
            return channel.id.takeIf { channelAllowed(manager, channel) }
        }

        internal fun notificationStates(context: Context): Map<String, String> {
            val manager = context.getSystemService(NotificationManager::class.java)
            fun state(channel: NotificationChannel?) = when {
                android.os.Build.VERSION.SDK_INT < 26 -> "legacy"
                channel == null -> "missing"
                channelAllowed(manager, channel) -> "allowed"
                else -> "blocked"
            }
            return mapOf(
                "app" to if (BackgroundWorkerNotification.appAllowed(context)) "allowed" else "blocked",
                "messages" to state(resolvedMessagesChannel(context)),
                "background" to state(
                    if (android.os.Build.VERSION.SDK_INT >= 26)
                        manager.getNotificationChannel(BackgroundWorkerNotification.CHANNEL) else null
                )
            )
        }

        private fun cardGate(context: Context, scope: String?): String? {
            val store = store(context)
            return when {
                store.getBoolean("startupSuspended", false) -> "startup_suspended"
                !store.contains("account") -> "account_unavailable"
                scope == null -> "lease_unavailable"
                store.getString("scope", null) != scope -> "scope_changed"
                store.getString("rejectedScope", null) == scope -> "lease_rejected"
                System.currentTimeMillis() >= store.getLong("expiry", 0) -> "lease_expired"
                !BackgroundWorkerNotification.appAllowed(context) -> "app_blocked"
                channelId(context) == null -> "messages_unavailable"
                else -> null
            }
        }

        internal fun serviceGate(context: Context): String? = when {
            !BackgroundWorkerNotification.appAllowed(context) -> "app_blocked"
            channelId(context) == null -> "messages_unavailable"
            !BackgroundWorkerNotification.channelAllowed(context) -> "background_blocked"
            else -> null
        }

        private fun pollingRegistered(context: Context) =
            store(context).getBoolean("pollingRegistered", false)

        internal fun registerPolling(context: Context, report: (String) -> Unit) {
            serviceGate(context)?.let {
                report(it)
                return
            }
            if (!store(context).edit().putBoolean("pollingRegistered", true).commit()) {
                report("state_write_failed")
                return
            }
            val operation = runCatching { enqueue(WorkManager.getInstance(context)).result }.getOrNull()
            if (operation == null) {
                report("scheduler_unavailable")
                return
            }
            operation.addListener({
                report(if (runCatching { operation.get() }.isSuccess) "registered" else "scheduler_failed")
            }, ContextCompat.getMainExecutor(context))
        }

        internal fun suspendStartup(context: Context): Boolean {
            pendingScope = null
            val committed = store(context).edit().putBoolean("startupSuspended", true)
                .remove("scope").remove("expiry").commit()
            invalidateActiveRun?.invoke()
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
            clearFavorites(store(context).edit()).remove("startupSuspended").remove("scope")
                .remove("expiry").remove("account").remove("cursor").remove("since")
                .remove("defer").remove("rejectedScope").remove("lastCompleted").commit()
            if (!pollingRegistered(context)) {
                runCatching { WorkManager.getInstance(context).cancelUniqueWork(JOB) }
            }
            runCatching { cancelPosted(context) }
            if (!AlertForegroundService.ownsPolling) BackgroundWorkerNotification.hide(context)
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

        internal fun activate(context: Context, accountKey: String): String? {
            val store = store(context)
            val previous = store.getString("account", null)
            // Each publication invalidates a running worker's snapshot.
            val scope = UUID.randomUUID().toString()
            invalidateActiveRun?.invoke()
            val edit = store.edit().remove("scope").remove("expiry").remove("rejectedScope")
            if (accountKey != previous) {
                cancelPosted(context)
                if (!AlertForegroundService.ownsPolling) BackgroundWorkerNotification.hide(context)
                clearFavorites(edit)
                edit.putString("account", accountKey).putLong("since", System.currentTimeMillis())
                    .remove("cursor").remove("defer").remove("lastCompleted")
            }
            pendingScope = if (edit.commit()) scope else null
            return pendingScope
        }

        internal fun schedule(
            context: Context,
            scope: String,
            expiry: Long,
            operation: () -> androidx.work.Operation = { enqueue(WorkManager.getInstance(context)) },
            favoritesSeconds: Int? = null,
            report: (Map<String, String>) -> Unit
        ) {
            val store = store(context)
            fun result(job: String, card: String) {
                val event = if (job == "registered") "schedule_registered" else "schedule=$job"
                val states = runCatching { notificationStates(context) }.getOrDefault(emptyMap())
                Log.i(LOG_TAG, "$event card=$card " +
                    states.entries.joinToString(" ") { "${it.key}=${it.value}" })
                report(states + mapOf("job" to job, "card" to card))
            }
            if (pendingScope != scope) {
                result("scope_changed", "scope_changed")
                return
            }
            pendingScope = null
            val edit = store.edit().remove("startupSuspended").putString("scope", scope)
                .putLong("expiry", expiry)
            if (favoritesSeconds != null) {
                if (favoritesSeconds in setOf(30, 60, 300, 900, 1800, 3600, 7200, 14400, 28800)) {
                    edit.putInt("favoritesSeconds", favoritesSeconds)
                    if (!store.contains("favoritesSince")) {
                        val now = System.currentTimeMillis()
                        edit.putLong("favoritesSince", now).putLong("favoritesAttempt", now)
                    }
                } else {
                    edit.putInt("favoritesSeconds", 0)
                }
            }
            if (!edit.commit()) {
                result("state_write_failed", "not_scheduled")
                return
            }

            if (AlertForegroundService.backgroundStopped(context)) {
                result("user_stopped", "not_scheduled")
                return
            }
            serviceGate(context)?.let {
                result(it, it)
                return
            }

            fun failure(reason: String) {
                if (store.getString("scope", null) == scope) {
                    store.edit().remove("scope").commit()
                }
                result(reason, "not_scheduled")
            }

            val future = runCatching { operation().result }.getOrNull()
            if (future == null) {
                failure("scheduler_unavailable")
                return
            }
            future.addListener({
                if (runCatching { future.get() }.isFailure) {
                    failure("scheduler_failed")
                } else {
                    if (store.getString("scope", null) != scope) {
                        result("registered", "scope_changed")
                    } else {
                        result("registered", AlertForegroundService.cardState)
                    }
                }
            }, ContextCompat.getMainExecutor(context))
        }

        fun uiChannel(activity: MainActivity, engine: FlutterEngine): MethodChannel {
            val store = store(activity)
            return MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also { channel ->
                channel.setMethodCallHandler { call, reply ->
                    when (call.method) {
                        "prepareNotificationChannels" ->
                            reply.success(activity.notificationEnable.prepareChannels())
                        "enableNotificationChannels" ->
                            activity.notificationEnable.enable { reply.success(it) }
                        "prepareStartup" -> {
                            reply.success(prepareStartup(activity, call.arguments as String?))
                        }
                        "activate" -> reply.success(activate(activity, call.arguments as String))
                        "schedule" -> {
                            val scope = call.argument<String>("scope")!!
                            val expiry = call.argument<Number>("expiry")!!.toLong()
                            schedule(activity, scope, expiry,
                                favoritesSeconds = call.argument<Int>("favoriteSeconds")
                            ) { reply.success(it) }
                        }
                        "pause", "disable" -> {
                            if (call.method == "pause" && call.arguments == true) {
                                reply.success(suspendStartup(activity))
                                return@setMethodCallHandler
                            }
                            pendingScope = null
                            invalidateActiveRun?.invoke()
                            val edit = store.edit().remove("scope").remove("expiry").remove("rejectedScope")
                            if (call.method == "disable") {
                                activity.notificationEnable.cancelLaunch()
                                clearFavorites(edit)
                                AlertForegroundService.stop(activity, "alerts_disabled")
                                edit.remove("startupSuspended").remove("account").remove("cursor").remove("since")
                                    .remove("defer").remove("lastCompleted")
                                if (!pollingRegistered(activity)) {
                                    runCatching { WorkManager.getInstance(activity).cancelUniqueWork(JOB) }
                                }
                                runCatching { cancelPosted(activity) }
                                if (!AlertForegroundService.ownsPolling) BackgroundWorkerNotification.hide(activity)
                            }
                            reply.success(edit.commit())
                        }
                        "favoritesBackoff" -> {
                            val accountKey = call.argument<String>("account")
                            if (accountKey == null || accountKey != account(context = activity)) {
                                reply.success(0L)
                            } else {
                                val until = call.argument<Number>("until")?.toLong()
                                if (until != null && until > deferUntil(activity)) {
                                    store.edit().putLong("defer", until).commit()
                                }
                                reply.success(deferUntil(activity))
                            }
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
            val body = fields["body"]?.takeIf { it.isNotBlank() } ?: "Message content unavailable"
            val notification = NotificationCompat.Builder(context, channel)
                .setSmallIcon(R.drawable.res_notification_icon)
                .setContentTitle(fields["title"]?.takeIf { it.isNotBlank() } ?: "WebexLite")
                .setContentText(body)
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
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
