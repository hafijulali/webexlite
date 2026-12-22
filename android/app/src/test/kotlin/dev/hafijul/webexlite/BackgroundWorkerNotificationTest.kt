package dev.hafijul.webexlite

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import androidx.work.ListenableWorker
import androidx.work.testing.TestListenableWorkerBuilder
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
        status.show(context)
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

    @Test fun workerSkipsHideTheCardWhenAuthorityIsUnavailable() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val store = context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
        MessageAlertWork.foreground = false
        for ((scope, expiry) in listOf(null to Long.MAX_VALUE, "scope" to 0L, "scope" to Long.MAX_VALUE)) {
            store.edit().clear().putString("scope", scope).putLong("expiry", expiry).commit()
            status.show(context)
            assertEquals(status.CHANNEL, manager.activeNotifications.single().tag)

            val worker = TestListenableWorkerBuilder.from(context, MessageAlertWork::class.java).build()
            assertEquals(ListenableWorker.Result.success(), runBlocking { worker.doWork() })
            assertEquals(0, manager.activeNotifications.size)
        }
    }
}
