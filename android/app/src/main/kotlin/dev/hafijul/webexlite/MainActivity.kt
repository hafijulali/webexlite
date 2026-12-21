package dev.hafijul.webexlite

import android.app.ActivityManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var startupChannel: MethodChannel? = null
    private var updateChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        updateChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "webexlite/updates"
        ).also { it.setMethodCallHandler(AppUpdateBridge(this)) }
        startupChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "webexlite/startup"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.arguments != null) {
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updateChannel?.setMethodCallHandler(null)
        updateChannel = null
        startupChannel?.setMethodCallHandler(null)
        startupChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
