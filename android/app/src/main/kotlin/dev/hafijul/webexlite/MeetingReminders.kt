package dev.hafijul.webexlite

import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.RingtoneManager
import android.os.Build
import android.provider.Settings
import android.text.format.DateFormat
import androidx.core.app.NotificationCompat
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.Date
import java.util.UUID
import java.util.concurrent.TimeUnit

/** One pending notification per fetched occurrence for the active account. */
internal object MeetingReminders {
    private const val STORE = "meeting_reminders"
    private const val CHANNEL = "meeting_reminders"
    private const val PENDING = "pending."
    private const val SENT = "sent."
    private val leads = setOf(0, 5, 10, 15, 30, 60)

    private data class Reminder(val title: String, val start: Long, val token: String) {
        fun encode() = JSONObject().put("title", title).put("start", start)
            .put("token", token).toString()

        companion object {
            fun decode(value: String) = JSONObject(value).let {
                Reminder(it.getString("title"), it.getLong("start"), it.getString("token"))
            }
        }
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences(STORE, Context.MODE_PRIVATE)

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    private fun meetingsChannel(context: Context): NotificationChannel? {
        if (Build.VERSION.SDK_INT < 26) return null
        val manager = manager(context)
        if (manager.getNotificationChannel(CHANNEL) == null) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL, "Meeting reminders", NotificationManager.IMPORTANCE_HIGH
            ))
        }
        return manager.getNotificationChannel(CHANNEL)
    }

    private fun tone(context: Context, channel: NotificationChannel?): String? {
        if (channel == null) return null
        val sound = channel.sound
        return if (sound == null) "Silent" else runCatching {
            RingtoneManager.getRingtone(context, sound)?.getTitle(context)
        }.getOrNull() ?: "System settings"
    }

    fun handle(activity: Activity, call: MethodCall, reply: MethodChannel.Result) {
        try {
            when (call.method) {
                "settings" -> reply.success(mapOf(
                    "lead" to prefs(activity).getInt("lead", 10),
                    "messageTone" to if (Build.VERSION.SDK_INT >= 26)
                        tone(activity, MessageAlertWork.resolvedMessagesChannel(activity)) else null,
                    "meetingTone" to tone(activity, meetingsChannel(activity))
                ))
                "openTone" -> {
                    check(Build.VERSION.SDK_INT >= 26)
                    val channel = when (call.arguments as? String) {
                        "message" -> MessageAlertWork.resolvedMessagesChannel(activity)
                        "meeting" -> meetingsChannel(activity)
                        else -> null
                    }
                    checkNotNull(channel)
                    activity.startActivity(Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, channel.id))
                    reply.success(null)
                }
                "bind" -> {
                    bind(activity, call.arguments as? String)
                    reply.success(null)
                }
                "fetched" -> {
                    val owner = checkNotNull(call.argument<String>("owner"))
                    val meetings = checkNotNull(call.argument<List<Map<String, Any?>>>("meetings"))
                    fetched(activity, owner, meetings)
                    reply.success(null)
                }
                "setLead" -> {
                    setLead(activity, call.arguments as Int)
                    reply.success(null)
                }
                else -> reply.notImplemented()
            }
        } catch (_: Exception) {
            reply.error("meeting_notifications", "Notification settings unavailable", null)
        }
    }

    @Synchronized
    fun bind(context: Context, owner: String?) {
        val prefs = prefs(context)
        if (prefs.getString("owner", null) != owner) {
            val old = prefs.all.keys.filter { it.startsWith(PENDING) }
            val edit = prefs.edit().putString("owner", owner)
            old.forEach { edit.remove(it) }
            check(edit.commit())
            old.forEach { cancel(context, it.removePrefix(PENDING)) }
            manager(context).activeNotifications.filter { it.tag?.startsWith(PENDING) == true }
                .forEach { manager(context).cancel(it.tag, it.id) }
        } else if (owner != null) {
            restore(context, ExistingWorkPolicy.KEEP)
        }
    }

    @Synchronized
    fun fetched(context: Context, owner: String, meetings: List<Map<String, Any?>>) {
        val prefs = prefs(context)
        if (prefs.getString("owner", null) != owner) return
        val lead = prefs.getInt("lead", 10)
        val now = System.currentTimeMillis()
        val oldest = now - TimeUnit.DAYS.toMillis(90)
        val pending = prefs.all
        val edit = prefs.edit()
        val cancellations = mutableSetOf<String>()
        val schedules = mutableMapOf<String, Pair<Reminder, ExistingWorkPolicy>>()
        for ((key, time) in pending) {
            if (key.startsWith(SENT) && time is Long && time < oldest) edit.remove(key)
        }
        for (row in meetings.distinctBy { it["id"] }) {
            val id = row["id"] as? String ?: continue
            val key = MessageAlertWork.deliveryKey(owner.substringBefore('/') + "/" + id)
                .removePrefix(SENT)
            val entry = PENDING + key
            val previous = (pending[entry] as? String)?.let(Reminder::decode)
            val title = row["title"] as? String
            val start = (row["start"] as? Number)?.toLong()
            if (start == null || start <= now || title.isNullOrBlank()) {
                if (previous != null) edit.remove(entry)
                cancellations.add(key)
                continue
            }
            if (pending.containsKey(SENT + key)) continue
            val changed = previous == null || previous.start != start || previous.title != title
            val next = if (changed) Reminder(title, start, UUID.randomUUID().toString())
                else checkNotNull(previous)
            if (changed) edit.putString(entry, next.encode())
            if (lead != 0) schedules[key] = next to
                if (changed) ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP
        }
        check(edit.commit())
        cancellations.forEach { cancel(context, it) }
        for ((key, pendingWork) in schedules) {
            val (reminder, policy) = pendingWork
            schedule(context, key, reminder, lead, policy)
        }
    }

    @Synchronized
    fun setLead(context: Context, lead: Int) {
        require(lead in leads)
        check(prefs(context).edit().putInt("lead", lead).commit())
        restore(context, ExistingWorkPolicy.REPLACE)
    }

    private fun restore(context: Context, policy: ExistingWorkPolicy) {
        val prefs = prefs(context)
        val lead = prefs.getInt("lead", 10)
        val now = System.currentTimeMillis()
        for ((entry, value) in prefs.all) {
            if (!entry.startsWith(PENDING) || value !is String) continue
            val key = entry.removePrefix(PENDING)
            val reminder = Reminder.decode(value)
            if (reminder.start <= now) {
                check(prefs.edit().remove(entry).commit())
                cancel(context, key)
            } else if (lead == 0) {
                cancel(context, key)
            } else {
                schedule(context, key, reminder, lead, policy)
            }
        }
    }

    internal fun delayMillis(start: Long, lead: Int, now: Long) =
        (start - TimeUnit.MINUTES.toMillis(lead.toLong()) - now).coerceAtLeast(0)

    private fun schedule(context: Context, key: String, reminder: Reminder,
                         lead: Int, policy: ExistingWorkPolicy) {
        val work = OneTimeWorkRequestBuilder<MeetingReminderWorker>()
            .setInputData(workDataOf("key" to key, "token" to reminder.token, "lead" to lead))
            .setInitialDelay(delayMillis(reminder.start, lead, System.currentTimeMillis()),
                TimeUnit.MILLISECONDS)
            .build()
        WorkManager.getInstance(context).enqueueUniqueWork(PENDING + key, policy, work)
    }

    private fun cancel(context: Context, key: String) {
        WorkManager.getInstance(context).cancelUniqueWork(PENDING + key)
        manager(context).cancel(PENDING + key, 1)
    }

    @Synchronized
    fun deliver(context: Context, key: String, token: String, lead: Int): Boolean {
        val prefs = prefs(context)
        val entry = PENDING + key
        val pending = prefs.getString(entry, null)?.let(Reminder::decode) ?: return true
        if (pending.token != token || lead == 0 || lead != prefs.getInt("lead", 10) ||
            prefs.getString("owner", null) == null || prefs.contains(SENT + key)) return true
        val now = System.currentTimeMillis()
        if (pending.start <= now) return prefs.edit().remove(entry).commit()
        if (delayMillis(pending.start, lead, now) > 0) return false
        val channel = meetingsChannel(context)
        if (!BackgroundWorkerNotification.appAllowed(context) ||
            (Build.VERSION.SDK_INT >= 26 &&
                (channel == null || !MessageAlertWork.channelAllowed(manager(context), channel)))) {
            // Keep the occurrence for a later fetch or settings change while still eligible.
            return true
        }
        val start = Date(pending.start)
        val date = DateFormat.getMediumDateFormat(context).format(start)
        val time = DateFormat.getTimeFormat(context).format(start)
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName)
        val openApp = open?.let {
            android.app.PendingIntent.getActivity(context, 0, it,
                android.app.PendingIntent.FLAG_IMMUTABLE)
        }
        val notification = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.res_notification_icon)
            .setContentTitle(pending.title)
            .setContentText(context.getString(R.string.meeting_reminder_starts, date, time))
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setDefaults(NotificationCompat.DEFAULT_SOUND)
            .setOnlyAlertOnce(true)
            .setAutoCancel(true)
            .setContentIntent(openApp)
            .build()
        // Reserve before posting, as with message alerts, to avoid replay after process death.
        if (!prefs.edit().putLong(SENT + key, now).remove(entry).commit()) return false
        try {
            manager(context).notify(entry, 1, notification)
        } catch (_: SecurityException) {
            // Permission may have changed between the guard and notify.
        }
        return true
    }
}

class MeetingReminderWorker(context: Context, params: WorkerParameters) : Worker(context, params) {
    override fun doWork(): Result {
        val key = inputData.getString("key") ?: return Result.success()
        val token = inputData.getString("token") ?: return Result.success()
        return if (MeetingReminders.deliver(applicationContext, key, token,
                inputData.getInt("lead", 0))) Result.success() else Result.retry()
    }
}
