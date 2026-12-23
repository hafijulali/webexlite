package dev.hafijul.webexlite

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.work.WorkManager
import androidx.work.testing.WorkManagerTestInitHelper
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class NotificationEnableTest {
    private val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
    private val manager = activity.getSystemService(NotificationManager::class.java)
    private val reports = mutableListOf<Map<String, String>>()
    private val bridge = NotificationEnable(activity) { reports.add(it) }
    private val status = BackgroundWorkerNotification
    private val messages = "basic_channel_upgraded"

    private fun addMessages(importance: Int = NotificationManager.IMPORTANCE_HIGH) {
        manager.createNotificationChannel(NotificationChannel(messages, "Messages", importance))
    }

    private fun enable(): String? {
        var result: String? = null
        bridge.enable { result = it }
        return result
    }

    @Test fun prepareRegistersStatusWithoutAccountAndRequestsPluginOnlyForMissingMessages() {
        assertTrue(bridge.prepareChannels())
        val channel = manager.getNotificationChannel(status.CHANNEL)
        assertEquals("Background Notification", channel.name)
        assertEquals(NotificationManager.IMPORTANCE_LOW, channel.importance)
        assertNull(channel.sound)
        assertFalse(channel.shouldVibrate())
        addMessages()
        assertFalse(bridge.prepareChannels())
        assertNull(manager.getNotificationChannel("basic_channel"))
        assertTrue(manager.activeNotifications.isEmpty())
    }

    @Test fun requestsStandardPermissionAndChecksBothChannelsAfterGrant() {
        addMessages()
        bridge.prepareChannels()
        shadowOf(activity).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        var result: String? = null
        bridge.enable { result = it }
        val request = shadowOf(activity).lastRequestedPermission
        assertArrayEquals(arrayOf(Manifest.permission.POST_NOTIFICATIONS), request.requestedPermissions)
        assertNull(result)
        val dialog = shadowOf(activity).nextStartedActivityForResult
        assertEquals(request.requestCode, dialog.requestCode)
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        bridge.onPermissionResult(request.requestCode, intArrayOf(PackageManager.PERMISSION_GRANTED))
        assertEquals("granted", result)
        assertNull(shadowOf(activity).nextStartedActivityForResult)
        assertTrue(manager.activeNotifications.isEmpty())
    }

    @Test fun persistedRuntimeDenialRoutesToSettingsAndReturningDoesNotRequestAgain() {
        addMessages()
        bridge.prepareChannels()
        shadowOf(activity).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        var result: String? = null
        bridge.enable { result = it }
        val request = shadowOf(activity).lastRequestedPermission
        assertEquals(request.requestCode, shadowOf(activity).nextStartedActivityForResult.requestCode)
        bridge.onPermissionResult(request.requestCode, intArrayOf(PackageManager.PERMISSION_DENIED))
        assertEquals("denied", result)
        val settings = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, settings.intent.action)
        bridge.onSettingsResult(settings.requestCode)
        assertNull(shadowOf(activity).nextStartedActivityForResult)
    }

    @Test fun appBlockOpensAppSettingsAndReturningDoesNotReprompt() {
        addMessages()
        bridge.prepareChannels()
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(manager).setNotificationsEnabled(false)
        assertEquals("denied", enable())
        assertEquals(mapOf(
            "event" to "enable", "result" to "app_blocked", "app" to "blocked",
            "messages" to "allowed", "background" to "allowed", "card" to "inactive"
        ), reports.single())
        val settings = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, settings.intent.action)
        assertTrue(bridge.onSettingsResult(settings.requestCode))
        assertEquals("settings_return", reports.last()["event"])
        assertNull(shadowOf(activity).nextStartedActivityForResult)
        assertNull(shadowOf(activity).lastRequestedPermission)
    }

    @Test fun channelBlockRoutesToResolvedMessagesOrStatusWithoutChangingChoices() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages(NotificationManager.IMPORTANCE_NONE)
        manager.createNotificationChannel(
            NotificationChannel(status.CHANNEL, "Background worker", NotificationManager.IMPORTANCE_NONE)
        )
        assertFalse(bridge.prepareChannels())
        assertEquals("Background Notification", manager.getNotificationChannel(status.CHANNEL).name)
        assertEquals("denied", enable())
        val chatSettings = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS, chatSettings.intent.action)
        assertEquals(messages, chatSettings.intent.getStringExtra(Settings.EXTRA_CHANNEL_ID))
        assertEquals(NotificationManager.IMPORTANCE_NONE,
            manager.getNotificationChannel(status.CHANNEL).importance)
        manager.createNotificationChannel(
            NotificationChannel("basic_channel", "Messages", NotificationManager.IMPORTANCE_HIGH)
        )
        bridge.onSettingsResult(chatSettings.requestCode)
        assertNull(shadowOf(activity).nextStartedActivityForResult)
        assertEquals("denied", enable())
        val cardSettings = shadowOf(activity).nextStartedActivityForResult
        assertEquals(status.CHANNEL, cardSettings.intent.getStringExtra(Settings.EXTRA_CHANNEL_ID))
        assertEquals("basic_channel", MessageAlertWork.channelId(activity))
    }

    @Test fun visibleEnableStartsServiceOnceWithoutReplacingWorker() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages()
        bridge.prepareChannels()
        WorkManagerTestInitHelper.initializeTestWorkManager(activity)
        val jobs = WorkManager.getInstance(activity)
        MessageAlertWork.enqueue(jobs).result.get()
        val before = jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single()
        activity.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE).edit()
            .putString("scope", "current").putString("account", "test")
            .putLong("expiry", Long.MAX_VALUE).commit()
        val application = activity.application
        MessageAlertWork.foreground = true
        try {
            bridge.resume()
            assertNull(shadowOf(application).nextStartedService)
            assertEquals("granted", enable())
            val start = shadowOf(application).nextStartedService
            assertEquals(AlertForegroundService::class.java.name, start.component!!.className)
            assertTrue(AlertForegroundService.ownsPolling)
            assertEquals("granted", enable())
            assertNull(shadowOf(application).nextStartedService)
            assertTrue(manager.activeNotifications.isEmpty())
            assertEquals(before.id, jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single().id)

            AlertForegroundService.stop(activity, "test_stop", user = true)
            assertTrue(AlertForegroundService.backgroundStopped(activity))
            bridge.resume()
            assertNull(shadowOf(application).nextStartedService)
            assertEquals("granted", enable())
            assertNotNull(shadowOf(application).nextStartedService)
            assertFalse(AlertForegroundService.backgroundStopped(activity))
        } finally {
            AlertForegroundService.stop(activity, "test_cleanup")
            MessageAlertWork.foreground = false
        }
    }

    @Test fun enableBeforeSessionStartsOneCardAndRegistersOneWorker() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages()
        bridge.prepareChannels()
        WorkManagerTestInitHelper.initializeTestWorkManager(activity)
        val jobs = WorkManager.getInstance(activity)
        MessageAlertWork.foreground = true
        try {
            assertNull(MessageAlertWork.account(activity))
            assertEquals("granted", enable())
            val intent = shadowOf(activity.application).nextStartedService
            assertNotNull(intent)
            val controller = Robolectric.buildService(AlertForegroundService::class.java, intent).create()
            val service = controller.get()
            service.onStartCommand(intent, 0, 1)
            assertEquals("active", AlertForegroundService.cardState)
            assertNull(MessageAlertWork.pollingScope(activity))
            val job = jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single()

            val scope = MessageAlertWork.activate(activity, "first")!!
            MessageAlertWork.schedule(activity, scope, Long.MAX_VALUE) {}
            assertEquals(scope, MessageAlertWork.pollingScope(activity))
            assertEquals("active", AlertForegroundService.cardState)
            assertNull(shadowOf(activity.application).nextStartedService)
            assertEquals(job.id, jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single().id)

            MessageAlertWork.invalidate(activity)
            assertNull(MessageAlertWork.pollingScope(activity))
            assertEquals("active", AlertForegroundService.cardState)
            assertEquals(job.id, jobs.getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().single().id)
            assertNotNull(shadowOf(service).lastForegroundNotification)
            controller.destroy()
        } finally {
            AlertForegroundService.stop(activity, "test_cleanup")
            MessageAlertWork.foreground = false
        }
    }

    @Test fun favoritesDeadlineUsesCadenceAndServerDelayWithoutStartingService() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages()
        bridge.prepareChannels()
        WorkManagerTestInitHelper.initializeTestWorkManager(activity)
        val state = activity.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val scope = MessageAlertWork.activate(activity, "synthetic")!!
        MessageAlertWork.schedule(activity, scope, now + 120_000, favoritesSeconds = 30) {}
        state.edit().putLong("favoritesAttempt", now).commit()
        assertEquals(30_000L, MessageAlertWork.favoritesDelay(activity, now))
        assertEquals(1L, MessageAlertWork.favoritesDelay(activity, now + 29_999))
        assertEquals(0L, MessageAlertWork.favoritesDelay(activity, now + 30_000))
        state.edit().putLong("defer", now + 75_000).commit()
        assertEquals(45_000L, MessageAlertWork.favoritesDelay(activity, now + 30_000))
        assertEquals(Long.MAX_VALUE, MessageAlertWork.favoritesDelay(activity, now + 120_000))
        assertNull(shadowOf(activity.application).nextStartedService)
        AlertForegroundService.stop(activity, "test_stop", user = true)
        assertEquals(Long.MAX_VALUE, MessageAlertWork.favoritesDelay(activity, now + 75_000))
    }

    @Test fun grantedEnableDefersServiceUntilVisibleButRegistersWorkerImmediately() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages()
        bridge.prepareChannels()
        WorkManagerTestInitHelper.initializeTestWorkManager(activity)
        MessageAlertWork.foreground = false
        try {
            assertEquals("granted", enable())
            assertNull(shadowOf(activity.application).nextStartedService)
            assertEquals(1, WorkManager.getInstance(activity)
                .getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().size)
            MessageAlertWork.foreground = true
            bridge.resume()
            assertNotNull(shadowOf(activity.application).nextStartedService)
            bridge.resume()
            assertNull(shadowOf(activity.application).nextStartedService)
        } finally {
            AlertForegroundService.stop(activity, "test_cleanup")
            MessageAlertWork.foreground = false
        }
    }

    @Test fun deniedPermissionDoesNotRegisterPolling() {
        addMessages()
        bridge.prepareChannels()
        WorkManagerTestInitHelper.initializeTestWorkManager(activity)
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        shadowOf(manager).setNotificationsEnabled(false)
        MessageAlertWork.foreground = true
        try {
            assertEquals("denied", enable())
            assertTrue(WorkManager.getInstance(activity)
                .getWorkInfosForUniqueWork(MessageAlertWork.JOB).get().isEmpty())
            assertNull(shadowOf(activity.application).nextStartedService)
        } finally {
            MessageAlertWork.foreground = false
        }
    }

    @Test fun swipingForegroundCardKeepsPollingUntilTimeout() {
        shadowOf(activity).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        addMessages()
        bridge.prepareChannels()
        activity.getSharedPreferences(MessageAlertWork.JOB, Context.MODE_PRIVATE).edit()
            .putString("scope", "current").putString("account", "test")
            .putLong("expiry", Long.MAX_VALUE).commit()
        MessageAlertWork.foreground = true
        try {
            assertEquals("granted", enable())
            val intent = shadowOf(activity.application).nextStartedService
            val controller = Robolectric.buildService(AlertForegroundService::class.java, intent).create()
            val service = controller.get()
            assertEquals(android.app.Service.START_NOT_STICKY, service.onStartCommand(intent, 0, 1))
            assertEquals("active", AlertForegroundService.cardState)
            val foreground = shadowOf(service).lastForegroundNotification
            assertEquals(status.CHANNEL, foreground.channelId)
            assertEquals("WebexLite Notification",
                foreground.extras.getString(android.app.Notification.EXTRA_TITLE))

            val deletion = shadowOf(foreground.deleteIntent).savedIntent
            BackgroundWorkerDismissalReceiver().onReceive(activity, deletion)
            assertTrue(AlertForegroundService.ownsPolling)
            assertFalse(AlertForegroundService.backgroundStopped(activity))
            assertFalse(shadowOf(service).isStoppedBySelf)

            service.onTimeout(1, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            assertFalse(AlertForegroundService.ownsPolling)
            assertFalse(AlertForegroundService.backgroundStopped(activity))
            assertTrue(shadowOf(service).isStoppedBySelf)
            controller.destroy()
        } finally {
            AlertForegroundService.stop(activity, "test_cleanup")
            MessageAlertWork.foreground = false
        }
    }

    @Test @Config(sdk = [25])
    fun oldAndroidUsesAppDetailsWhenBlockedWithoutRequestingRuntimePermission() {
        assertFalse(bridge.prepareChannels())
        assertEquals("granted", enable())
        shadowOf(manager).setNotificationsEnabled(false)
        assertEquals("denied", enable())
        val settings = shadowOf(activity).nextStartedActivityForResult
        assertEquals(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, settings.intent.action)
        assertEquals(activity.packageName, settings.intent.data?.schemeSpecificPart)
        assertNull(shadowOf(activity).lastRequestedPermission)
    }
}
