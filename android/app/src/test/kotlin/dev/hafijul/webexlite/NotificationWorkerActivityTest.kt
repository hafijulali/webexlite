package dev.hafijul.webexlite

import android.content.Context
import androidx.work.ListenableWorker
import androidx.work.testing.TestListenableWorkerBuilder
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import kotlin.concurrent.thread

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class NotificationWorkerActivityTest {
    @Test
    fun nativeWorkerPersistsNoAccountAndDisabledGatesWithoutAnEngine() {
        val context = RuntimeEnvironment.getApplication()
        val file = File(context.filesDir, "notification-worker-native.tsv")
        val worker = TestListenableWorkerBuilder.from(context, MessageAlertWork::class.java).build()
        assertEquals(ListenableWorker.Result.success(), runBlocking { worker.doWork() })
        context.getSharedPreferences("webexlite.alert_service", Context.MODE_PRIVATE)
            .edit().putBoolean("stopped", true).commit()
        assertEquals(ListenableWorker.Result.success(), runBlocking { worker.doWork() })

        val records = file.readLines().map { it.split('\t') }
        assertEquals(listOf("start", "skip", "start", "skip"), records.map { it[4] })
        assertEquals(listOf("invoked", "account_unavailable", "invoked", "user_stopped"),
            records.map { it[6] })
        assertTrue(records.all { it[1] == "UTC" && it[2] == "android_workmanager" &&
            it[3] == "scheduler" && it[5].toLong() >= 0 })
    }

    @Test
    fun serviceAndSchedulerWritesRetainOnlyTheNewest256AtomicRecords() {
        val context = RuntimeEnvironment.getApplication()
        val writers = listOf("android_foreground" to "service", "android_workmanager" to "scheduler")
            .map { (worker, trigger) ->
                thread {
                    repeat(100) {
                        val activity = NotificationWorkerActivity(context, worker, trigger)
                        activity.end("skip", "account_unavailable")
                        activity.end("failure", "engine_failed")
                    }
                }
            }
        writers.forEach { it.join() }
        val records = File(context.filesDir, "notification-worker-native.tsv")
            .readLines().map { it.split('\t') }
        assertEquals(256, records.size)
        assertTrue(records.all { it.size == 7 && it[4] in listOf("start", "skip") })
    }
}
