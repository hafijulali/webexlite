package dev.hafijul.webexlite

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Binder
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    internal val notificationEnable by lazy {
        NotificationEnable(this) { alertChannel?.invokeMethod("notificationReport", it) }
    }
    private var meetingNotificationsChannel: MethodChannel? = null
    private var alertChannel: MethodChannel? = null
    private var startupChannel: MethodChannel? = null
    private var updateChannel: MethodChannel? = null
    private var recoveryDocumentsChannel: MethodChannel? = null
    private val recoveryDocuments by lazy { RecoveryDocuments(this) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        BackgroundWorkerNotification.hide(this)
        MessageAlertWork.suspendStartup(this)
        super.configureFlutterEngine(flutterEngine)
        alertChannel = MessageAlertWork.uiChannel(this, flutterEngine)
        meetingNotificationsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "webexlite/meeting_notifications"
        ).also { channel ->
            channel.setMethodCallHandler { call, reply -> MeetingReminders.handle(this, call, reply) }
        }
        updateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "webexlite/updates"
        ).also { it.setMethodCallHandler(AppUpdateBridge(this)) }
        recoveryDocumentsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "webexlite/read_only_recovery"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickRecoveryBackup" -> recoveryDocuments.pick(result)
                    "readRecoveryBackup" -> recoveryDocuments.read(result)
                    "closeRecoveryBackup" -> recoveryDocuments.closeInput(result)
                    "saveRecoveryExport" -> recoveryDocuments.save(call.arguments, result)
                    "recoveryExportCache" -> result.success(cacheDir.path)
                    else -> result.notImplemented()
                }
            }
        }
        startupChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "webexlite/startup"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.arguments != null && call.method !in
                    setOf("enterReadOnlyRecovery", "enterDataRecovery")) {
                    result.error("invalid_arguments", "This action takes no arguments.", null)
                } else {
                    when (call.method) {
                        "exit" -> {
                            // Runtime cleanup belongs to the Dart recovery controller.
                            // Acknowledge before posting termination; no fragile promise
                            // of automatic relaunch or reuse of partially opened writers.
                            result.success(true)
                            Handler(Looper.getMainLooper()).post {
                                try {
                                    finishAndRemoveTask()
                                } finally {
                                    Process.killProcess(Process.myPid())
                                }
                            }
                        }
                        "enterReadOnlyRecovery", "enterDataRecovery" -> {
                            runCatching { MessageAlertWork.invalidate(this) }
                            try {
                                val handoff = Intent(
                                    this, StartupRecoveryHandoffActivity::class.java
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                handoff.putExtras(Bundle().apply {
                                    putBinder(StartupRecoveryHandoffActivity.SENDER, Binder())
                                    val payload = call.arguments as? String
                                    if (call.method == "enterDataRecovery") {
                                        if (payload in setOf("import", "export")) {
                                            putString(StartupRecoveryActivity.DATA_ACTION, payload)
                                        }
                                    } else if (payload != null && SAFE_DIAGNOSTIC.matches(payload)) {
                                        putString(StartupRecoveryActivity.DIAGNOSTIC, payload)
                                    }
                                })
                                startActivity(handoff)
                                result.success(null)
                            } catch (_: RuntimeException) {
                                result.error(
                                    "recovery_unavailable",
                                    "Android could not launch read-only recovery.",
                                    null
                                )
                            } finally {
                                // Do not flush or close a failed database.
                                // Recovery, if allowed by Android, waits for
                                // binder death before rendering.
                                try {
                                    finishAndRemoveTask()
                                } finally {
                                    Process.killProcess(Process.myPid())
                                }
                            }
                        }
                        "resetLocalData" -> {
                            // Only called after explicit confirmation in the recovery UI.
                            // Android owns the deletion and may kill us before replying.
                            try {
                                val manager = getSystemService(Context.ACTIVITY_SERVICE)
                                    as? ActivityManager
                                if (manager?.clearApplicationUserData() == true) {
                                    result.success(true)
                                } else {
                                    result.error(
                                        "reset_rejected",
                                        "Android did not accept the data reset request.",
                                        null
                                    )
                                }
                            } catch (_: RuntimeException) {
                                result.error(
                                    "reset_unavailable",
                                    "Android could not reset local app data.",
                                    null
                                )
                            }
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        }
    }

    companion object {
        private val SAFE_DIAGNOSTIC = Regex("[A-Za-z0-9_/-]{1,320}")
    }

    @Deprecated("Uses the Android document picker activity result.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!notificationEnable.onSettingsResult(requestCode) &&
            !recoveryDocuments.onResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ) {
        if (!notificationEnable.onPermissionResult(requestCode, grantResults)) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        }
    }

    override fun onResume() {
        super.onResume()
        MessageAlertWork.foreground = true
        notificationEnable.resume()
    }

    override fun onPause() {
        MessageAlertWork.foreground = false
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        MessageAlertWork.takeTap(this)?.let { alertChannel?.invokeMethod("tap", it) }
    }

    override fun onDestroy() {
        notificationEnable.cancelLaunch()
        meetingNotificationsChannel?.setMethodCallHandler(null)
        meetingNotificationsChannel = null
        alertChannel?.setMethodCallHandler(null)
        recoveryDocuments.dispose()
        super.onDestroy()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        recoveryDocumentsChannel?.setMethodCallHandler(null)
        recoveryDocumentsChannel = null
        updateChannel?.setMethodCallHandler(null)
        updateChannel = null
        startupChannel?.setMethodCallHandler(null)
        startupChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
