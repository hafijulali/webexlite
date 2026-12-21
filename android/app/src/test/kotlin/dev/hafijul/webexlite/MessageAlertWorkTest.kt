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
import androidx.work.testing.WorkManagerTestInitHelper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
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
}
