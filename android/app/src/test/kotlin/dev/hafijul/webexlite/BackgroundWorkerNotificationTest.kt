package dev.hafijul.webexlite

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Looper
import androidx.lifecycle.MutableLiveData
import androidx.work.Operation
import androidx.work.ListenableWorker
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.impl.utils.futures.SettableFuture
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class BackgroundWorkerNotificationTest {
    private val context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val status = BackgroundWorkerNotification
    private val chatChannel = "basic_channel"

    @Test fun schedulerReportsAcceptanceSeparateFromCardAndRejectsFailedOperations() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        status.registerChannel(context)
        manager.createNotificationChannel(
            NotificationChannel(chatChannel, "Messages", NotificationManager.IMPORTANCE_HIGH)
        )
        fun operation(fail: Boolean) = object : Operation {
            override fun getState() = MutableLiveData<Operation.State>()
            override fun getResult() = SettableFuture.create<Operation.State.SUCCESS>().apply {
                if (fail) setException(IllegalStateException("fixture private error"))
                else set(Operation.SUCCESS)
            }
        }
        fun outcome(
            expiry: Long,
            enqueue: () -> Operation
        ): Map<String, String> {
            val scope = MessageAlertWork.activate(context, "synthetic-account")!!
            var report: Map<String, String>? = null
            MessageAlertWork.schedule(context, scope, expiry, enqueue) { report = it }
            shadowOf(Looper.getMainLooper()).idle()
            return report!!
        }

        val submitted = outcome(Long.MAX_VALUE) { operation(false) }
        assertEquals("registered", submitted["job"])
        assertEquals("inactive", submitted["card"])
        assertTrue(manager.activeNotifications.isEmpty())
        assertEquals("registered", outcome(0) { operation(false) }["job"])
        assertEquals("inactive", outcome(0) { operation(false) }["card"])
        assertEquals("scheduler_unavailable",
            outcome(Long.MAX_VALUE) { error("fixture private error") }["job"])
        val failed = outcome(Long.MAX_VALUE) { operation(true) }
        assertEquals("scheduler_failed", failed["job"])
        assertEquals("not_scheduled", failed["card"])
        assertTrue(manager.activeNotifications.isEmpty())
        assertNull(context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
            .getString("scope", null))
    }

    @Test fun reportsSubmissionAndDoesNotClaimDeliveryForBlockedOrFailedCards() {
        shadowOf(context).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertEquals("app_blocked", status.show(context))
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertEquals("failed", status.submit(context) { _, _ -> error("fixture private error") })
        assertEquals("submitted", status.show(context))
        assertEquals("already_visible", status.show(context))
        val card = manager.activeNotifications.single()
        val deletion = shadowOf(card.notification.deleteIntent).savedIntent
        BackgroundWorkerDismissalReceiver().onReceive(context, deletion)
        assertEquals("dismissed", status.show(context))
    }

    @Test fun postsOneQuietOngoingCardAndRevocationLeavesChatChannelAvailable() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        manager.createNotificationChannel(
            NotificationChannel(chatChannel, "Messages", NotificationManager.IMPORTANCE_HIGH)
        )
        status.show(context)
        status.show(context)

        val card = manager.activeNotifications.single()
        assertEquals(status.ID, card.id)
        assertEquals(status.CHANNEL, card.notification.channelId)
        assertTrue(card.notification.flags and Notification.FLAG_ONGOING_EVENT != 0)
        assertEquals("WebexLite Notification", card.notification.extras.getString(Notification.EXTRA_TITLE))
        assertEquals("Background message checks are enabled.",
            card.notification.extras.getString(Notification.EXTRA_TEXT))
        val channel = manager.getNotificationChannel(status.CHANNEL)
        assertEquals(NotificationManager.IMPORTANCE_LOW, channel.importance)
        assertNull(channel.sound)
        assertFalse(channel.shouldVibrate())

        status.hide(context, revoke = true)
        assertEquals(0, manager.activeNotifications.size)
        assertEquals(chatChannel, MessageAlertWork.channelId(context))
    }

    @Test fun respectsPermissionAndBlockedStatusChannel() {
        shadowOf(context).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        status.show(context)
        assertEquals(0, manager.activeNotifications.size)

        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        manager.deleteNotificationChannel(status.CHANNEL)
        manager.createNotificationChannel(
            NotificationChannel(status.CHANNEL, "Background worker", NotificationManager.IMPORTANCE_NONE)
        )
        manager.createNotificationChannel(
            NotificationChannel(chatChannel, "Messages", NotificationManager.IMPORTANCE_HIGH)
        )
        assertEquals("background_blocked", status.show(context))
        assertEquals(0, manager.activeNotifications.size)
        assertEquals(chatChannel, MessageAlertWork.channelId(context))
    }

    @Test fun dismissalSurvivesRepublishingButCannotDismissANewEnrollment() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        status.show(context)
        val deletion = manager.activeNotifications.single().notification.deleteIntent
        val intent = shadowOf(deletion).savedIntent
        BackgroundWorkerDismissalReceiver().onReceive(context, intent)

        status.show(context)
        assertEquals(0, manager.activeNotifications.size)

        status.hide(context, revoke = true)
        status.show(context)
        BackgroundWorkerDismissalReceiver().onReceive(context, intent)
        assertEquals(status.ID, manager.activeNotifications.single().id)
    }

    @Test fun chatClearPreservesCardAndClearsNativeAndUpgradedMessages() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        for (channel in listOf(chatChannel, "${chatChannel}_old")) {
            manager.createNotificationChannel(
                NotificationChannel(channel, "Messages", NotificationManager.IMPORTANCE_HIGH)
            )
        }
        status.show(context)
        manager.notify(2, Notification.Builder(context, "${chatChannel}_old").setSmallIcon(1).build())
        manager.notify("sent.synthetic", 3,
            Notification.Builder(context, chatChannel).setSmallIcon(1).build())

        MessageAlertWork.clearDisplayedChat(context)

        assertEquals(status.CHANNEL, manager.activeNotifications.single().tag)
    }

    @Test fun workerSkipsWithoutPostingACardWhenAuthorityIsUnavailable() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val store = context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
        MessageAlertWork.foreground = false
        for ((scope, expiry) in listOf(null to Long.MAX_VALUE, "scope" to 0L, "scope" to Long.MAX_VALUE)) {
            store.edit().clear().putString("scope", scope).putLong("expiry", expiry).commit()
            val worker = TestListenableWorkerBuilder.from(context, MessageAlertWork::class.java).build()
            assertEquals(ListenableWorker.Result.success(), runBlocking { worker.doWork() })
            assertEquals(0, manager.activeNotifications.size)
        }
    }
}
