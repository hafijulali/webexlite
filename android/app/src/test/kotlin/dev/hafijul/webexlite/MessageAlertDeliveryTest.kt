package dev.hafijul.webexlite

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class MessageAlertDeliveryTest {
    private val context = RuntimeEnvironment.getApplication()
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val store = context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
    private val fields = mapOf(
        "version" to "1", "roomId" to "synthetic-room", "accountUid" to "synthetic-account",
        "notificationEpoch" to "1", "eventId" to "event", "delivery" to "account/1/room/message"
    )
    private val key = MessageAlertWork.deliveryKey(fields.getValue("delivery"))
    private val channel = "basic_channel_upgrade"

    @Before fun grantPermission() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
    }

    @Test fun resolvesLiteralThenSuffixBeforeCheckingPermission() {
        assertNull(MessageAlertWork.channelId(context))
        manager.createNotificationChannel(NotificationChannel(channel, "Messages", NotificationManager.IMPORTANCE_LOW))
        assertEquals(channel, MessageAlertWork.channelId(context))
        manager.createNotificationChannel(NotificationChannel("basic_channel", "Messages", NotificationManager.IMPORTANCE_NONE))
        assertNull(MessageAlertWork.channelId(context))
        manager.deleteNotificationChannel("basic_channel")
        assertEquals(channel, MessageAlertWork.channelId(context))
        shadowOf(manager).setNotificationsEnabled(false)
        assertNull(MessageAlertWork.channelId(context))
    }

    @Test fun disabledUpgradedChannelIsNotReplacedByAnUnrelatedChannel() {
        manager.createNotificationChannel(NotificationChannel(channel, "Messages", NotificationManager.IMPORTANCE_NONE))
        manager.createNotificationChannel(NotificationChannel("other_channel", "Other", NotificationManager.IMPORTANCE_HIGH))
        assertNull(MessageAlertWork.channelId(context))
    }

    @Test fun reservationSurvivesInterruptionBeforePostingAndBlocksForeground() {
        assertNull(MessageAlertWork.post(context, store, fields, channel, authorized = { false }))
        assertEquals(0, manager.activeNotifications.size)
        assertEquals(0, MessageAlertWork.reserve(store, key))
        assertEquals("seen", MessageAlertWork.post(context, store, fields, channel))
        assertEquals(0, manager.activeNotifications.size)
    }

    @Test fun dismissedAlertIsNotRepostedAfterAnInterruptionAndTapIsScoped() {
        manager.createNotificationChannel(NotificationChannel(channel, "Messages", NotificationManager.IMPORTANCE_LOW))
        var id = 0
        runCatching {
            MessageAlertWork.post(context, store, fields, MessageAlertWork.channelId(context)!!) { tag, postedId, notification ->
                id = postedId
                manager.notify(tag, postedId, notification)
                error("simulated interruption immediately after posting")
            }
        }
        val posted = manager.activeNotifications.single()
        assertEquals(key, posted.tag)
        assertEquals(id, posted.id)
        assertEquals(channel, posted.notification.channelId)
        val tap = shadowOf(posted.notification.contentIntent).savedIntent
        assertNull(MessageAlertWork.takeTap(context, android.content.Intent(tap).putExtra("roomId", "wrong-room")))
        assertEquals(fields - "delivery", MessageAlertWork.takeTap(context, android.content.Intent(tap)))
        assertNull(MessageAlertWork.takeTap(context, android.content.Intent(tap)))
        manager.cancel(key, id)
        assertEquals("seen", MessageAlertWork.post(context, store, fields + ("eventId" to "retry"), channel))
        assertEquals(0, manager.activeNotifications.size)
    }

    @Test fun foregroundReservationAndBackgroundUseTheSameStableIdentifier() {
        val first = MessageAlertWork.reserve(store, key)
        assertTrue(first > 0)
        assertEquals("seen", MessageAlertWork.post(context, store, fields, channel))
        val secondStore = context.getSharedPreferences("separate-test", Context.MODE_PRIVATE)
        assertEquals(first, MessageAlertWork.reserve(secondStore, key))
    }
}
