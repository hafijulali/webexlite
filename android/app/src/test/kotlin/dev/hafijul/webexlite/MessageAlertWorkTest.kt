package dev.hafijul.webexlite

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.Configuration
import androidx.work.ListenableWorker
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.TestListenableWorkerBuilder
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertTrue
import androidx.work.testing.WorkManagerTestInitHelper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RuntimeEnvironment
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class MessageAlertWorkTest {
    @Test
    fun postsPreviewWithoutPuttingItInTapIntentOrDeliveryLedger() {
        val context = RuntimeEnvironment.getApplication()
        val store = context.getSharedPreferences("preview-test", Context.MODE_PRIVATE)
        val fixtures = listOf(
            "Synthetic message" to "Synthetic message",
            "Review & plan" to "Review & plan",
            "New attachment" to "New attachment",
            null to "Message content unavailable"
        )
        fixtures.forEachIndexed { index, (preview, expected) ->
            val fields = mutableMapOf(
                "delivery" to "synthetic-delivery-$index",
                "version" to "1",
                "roomId" to "synthetic-room",
                "accountUid" to "synthetic-account",
                "notificationEpoch" to "2",
                "eventId" to "synthetic-event-$index"
            )
            if (preview != null) fields["body"] = preview
            fields["title"] = "Fixture room"
            val result = MessageAlertWork.post(context, store, fields, "basic_channel",
                notify = { _, _, notification ->
                    assertEquals("Fixture room", notification.extras.getCharSequence(
                        android.app.Notification.EXTRA_TITLE).toString())
                    assertEquals(expected, notification.extras.getCharSequence(
                        android.app.Notification.EXTRA_TEXT).toString())
                    assertEquals(android.app.Notification.VISIBILITY_PRIVATE, notification.visibility)
                    val tap = org.robolectric.Shadows.shadowOf(notification.contentIntent).savedIntent
                    assertEquals(fields["roomId"], tap.getStringExtra("roomId"))
                    assertNull(tap.getStringExtra("body"))
                    assertNull(tap.getStringExtra("title"))
                })
            assertEquals("posted", result)
            assertEquals("seen", MessageAlertWork.post(context, store, fields, "basic_channel",
                notify = { _, _, _ -> error("Duplicate notification") }))
            assertTrue(store.all.values.none { it.toString().contains(expected) })
        }
    }

    @Test
    fun scheduleKeepsOneNetworkConstrainedPeriodicJobAndRetriesFailures() {
        val context = RuntimeEnvironment.getApplication()
        var invocations = 0
        var now = System.currentTimeMillis()
        val configuration = Configuration.Builder()
            .setClock { now }
            .setExecutor(SynchronousExecutor())
            .setTaskExecutor(SynchronousExecutor())
            .setWorkerFactory(object : WorkerFactory() {
                override fun createWorker(
                    appContext: Context,
                    workerClassName: String,
                    workerParameters: WorkerParameters
                ): ListenableWorker? {
                    if (workerClassName != MessageAlertWork::class.java.name) return null
                    return object : Worker(appContext, workerParameters) {
                        override fun doWork(): Result {
                            invocations++
                            return if (invocations == 1) Result.retry() else Result.success()
                        }
                    }
                }
            }).build()
        WorkManagerTestInitHelper.initializeTestWorkManager(context, configuration)
        val jobs = WorkManager.getInstance(context)
        val spec = MessageAlertWork.request().workSpec
        assertEquals(NetworkType.CONNECTED, spec.constraints.requiredNetworkType)
        assertEquals(TimeUnit.MINUTES.toMillis(15), spec.intervalDuration)
        assertEquals(BackoffPolicy.EXPONENTIAL, spec.backoffPolicy)
        assertEquals(TimeUnit.MINUTES.toMillis(1), spec.backoffDelayDuration)

        MessageAlertWork.enqueue(jobs).result.get()
        val scheduled = jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single()
        MessageAlertWork.enqueue(jobs).result.get()
        assertEquals(scheduled.id, jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single().id)
        assertEquals(0, invocations)
        val driver = WorkManagerTestInitHelper.getTestDriver(context)
        assertNotNull(driver)
        driver!!.setInitialDelayMet(scheduled.id)
        driver.setAllConstraintsMet(scheduled.id)
        val retried = jobs.getWorkInfoById(scheduled.id).get()!!
        assertEquals(1, invocations)
        assertEquals(WorkInfo.State.ENQUEUED, retried.state)
        assertEquals(1, retried.runAttemptCount)
        assertEquals(now + TimeUnit.MINUTES.toMillis(1), retried.nextScheduleTimeMillis)

        now = retried.nextScheduleTimeMillis
        // Each invocation consumes the driver's simulated constraints and delays.
        driver.setInitialDelayMet(scheduled.id)
        driver.setPeriodDelayMet(scheduled.id)
        driver.setAllConstraintsMet(scheduled.id)
        val completed = jobs.getWorkInfoById(scheduled.id).get()!!
        assertEquals(2, invocations)
        assertEquals(0, completed.runAttemptCount)
        assertEquals(WorkInfo.State.ENQUEUED, completed.state)
        assertEquals(now + TimeUnit.MINUTES.toMillis(15), completed.nextScheduleTimeMillis)
    }
    @Test
    fun coldRestorePreservesSameLoginDeadlineAndCursor() {
        val context = RuntimeEnvironment.getApplication()
        WorkManagerTestInitHelper.initializeTestWorkManager(context)
        val work = WorkManager.getInstance(context)
        val store = context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
        store.edit().putString("account", "account/1").putString("scope", "lease")
            .putLong("since", 17).putString("cursor", "pending").commit()
        MessageAlertWork.enqueue(work).result.get()
        val before = work.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single()

        MessageAlertWork.prepareStartup(context, "account/1")
        MessageAlertWork.enqueue(work).result.get()
        val after = work.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single()
        assertEquals(before.id, after.id)
        assertEquals(before.nextScheduleTimeMillis, after.nextScheduleTimeMillis)
        assertNull(store.getString("scope", null))
        assertTrue(store.getBoolean("startupSuspended", false))
        assertEquals("pending", store.getString("cursor", null))
        assertEquals(17L, store.getLong("since", 0))

        MessageAlertWork.prepareStartup(context, "account/2")
        assertEquals(WorkInfo.State.CANCELLED, work.getWorkInfoById(before.id).get()!!.state)
        assertNull(store.getString("scope", null))
        assertNull(store.getString("cursor", null))
    }
    @Test
    fun dueWorkDuringSuspendedStartupRetriesWithoutStartingFlutter() {
        val context = RuntimeEnvironment.getApplication()
        val store = context.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
        store.edit().putString("account", "account/1").putString("scope", "old")
            .putLong("expiry", Long.MAX_VALUE).putLong("since", 17L)
            .putString("cursor", "pending").commit()

        MessageAlertWork.suspendStartup(context)
        MessageAlertWork.foreground = false
        val worker = TestListenableWorkerBuilder.from(context, MessageAlertWork::class.java).build()
        // No Flutter runtime is installed in Robolectric. The real worker must
        // return before it constructs an engine, requests data, or posts.
        assertEquals(ListenableWorker.Result.retry(), runBlocking { worker.doWork() })
        assertEquals("pending", store.getString("cursor", null))
        assertEquals(17L, store.getLong("since", 0L))
        MessageAlertWork.prepareStartup(context, null)
        assertEquals(ListenableWorker.Result.success(), runBlocking { worker.doWork() })
        assertNull(store.getString("cursor", null))
    }
}
