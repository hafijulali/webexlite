package dev.hafijul.webexlite

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import androidx.work.WorkManager
import androidx.work.testing.WorkManagerTestInitHelper
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RuntimeEnvironment
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class MeetingRemindersTest {
    @Test
    fun replacesPendingWorkAndDispatchesOnlyOnePrivateLateReminder() {
        val context = RuntimeEnvironment.getApplication()
        val store = context.getSharedPreferences("meeting_reminders", Context.MODE_PRIVATE)
        val manager = context.getSystemService(NotificationManager::class.java)
        WorkManagerTestInitHelper.initializeTestWorkManager(context)
        val owner = "account/2"
        val id = MessageAlertWork.deliveryKey("account/occurrence").removePrefix("sent.")
        val entry = "pending." + id
        fun token() = JSONObject(store.getString(entry, null)!!).getString("token")
        val now = System.currentTimeMillis()
        val future = now + TimeUnit.MINUTES.toMillis(50)
        fun fetch(start: Long, title: String = "Cedar review") {
            MeetingReminders.fetched(context, owner,
                listOf(mapOf("id" to "occurrence", "start" to start, "title" to title)))
        }

        MeetingReminders.bind(context, owner)
        fetch(future)
        val first = token()
        fetch(future)
        assertEquals(first, token())
        val changed = future + TimeUnit.MINUTES.toMillis(5)
        fetch(changed)
        val second = token()
        assertNotEquals(first, second)
        assertEquals(changed, JSONObject(store.getString(entry, null)!!).getLong("start"))

        MeetingReminders.setLead(context, 15)
        assertTrue(MeetingReminders.deliver(context, id, second, 10))
        assertTrue(store.contains(entry))
        assertTrue(MeetingReminders.deliver(context, id, first, 15))
        assertTrue(store.contains(entry))
        assertTrue(manager.activeNotifications.isEmpty())

        MeetingReminders.fetched(context, owner, listOf(mapOf("id" to "occurrence")))
        assertFalse(store.contains(entry))
        assertTrue(WorkManager.getInstance(context).getWorkInfosForUniqueWork(entry)
            .get(3, TimeUnit.SECONDS).all { it.state.isFinished })
        fetch(now - 1000)
        assertFalse(store.contains(entry))

        // Persist a late meeting while off, then exercise its valid worker input.
        MeetingReminders.setLead(context, 0)
        fetch(now + TimeUnit.MINUTES.toMillis(2))
        assertTrue(store.contains(entry))
        val late = token()
        assertTrue(MeetingReminders.deliver(context, id, late, 0))
        MeetingReminders.setLead(context, 15)
        assertTrue(MeetingReminders.deliver(context, id, late, 15))
        assertTrue(store.contains("sent." + id))
        assertFalse(store.contains(entry))
        val notice = manager.activeNotifications.single().notification
        assertEquals("Cedar review", notice.extras.getString(Notification.EXTRA_TITLE))
        assertTrue(notice.extras.getCharSequence(Notification.EXTRA_TEXT).toString().startsWith("Starts "))
        assertEquals(Notification.VISIBILITY_PRIVATE, notice.visibility)
        assertEquals("meeting_reminders", notice.channelId)
        fetch(now + TimeUnit.MINUTES.toMillis(2))
        assertTrue(MeetingReminders.deliver(context, id, late, 15))
        assertEquals(1, manager.activeNotifications.size)
        MeetingReminders.bind(context, "another-account/2")
        assertTrue(manager.activeNotifications.isEmpty())
        fetch(future)
        assertFalse(store.contains(entry))
    }

    @Test
    fun initialDelayIsStartMinusLeadAndClampsLateFetch() {
        assertEquals(900_000L, MeetingReminders.delayMillis(1_800_000, 10, 300_000))
        assertEquals(0L, MeetingReminders.delayMillis(1_800_000, 10, 1_500_000))
    }
}
