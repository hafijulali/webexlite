package dev.hafijul.webexlite

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.IBinder
import android.os.storage.StorageManager
import android.os.RemoteException
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/** Starts a Flutter engine without registering the normal app plugins. */
class StartupRecoveryActivity : FlutterActivity() {
    private val documents by lazy { RecoveryDocuments(this) }
    private var secureStorageAttached = false
    private var ownsMaintenance = false

    override fun getInitialRoute(): String {
        val base = "/read-only-startup-recovery"
        val diagnostic = intent.getStringExtra(DIAGNOSTIC)
        val route = if (diagnostic == null) base else "$base/$diagnostic"
        val uri = Uri.parse(route).buildUpon()
        installedBuildLabel()?.let { uri.appendQueryParameter("build", it) }
        intent.getStringExtra(DATA_ACTION)?.let { uri.appendQueryParameter("data", it) }
        return uri.toString()
    }

    @Suppress("DEPRECATION")
    private fun installedBuildLabel(): String? {
        return try {
            val info = packageManager.getPackageInfo(packageName, 0)
            val version = info.versionName ?: return null
            val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                info.versionCode.toLong()
            }
            "$version+$code"
        } catch (_: RuntimeException) {
            null
        } catch (_: android.content.pm.PackageManager.NameNotFoundException) {
            null
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // Do not call super: generated plugin registration can initialize app
        // services before the read-only recovery screen is visible.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "webexlite/read_only_recovery")
            .setMethodCallHandler { call, result ->
                when {
                    call.method == "closeRecovery" && call.arguments == null -> {
                        result.success(null)
                        finish()
                    }
                    call.method == "resetLocalData" && call.arguments == null -> {
                        try {
                            val manager = getSystemService(android.app.ActivityManager::class.java)
                            if (manager?.clearApplicationUserData() == true) {
                                result.success(null)
                            } else {
                                result.error("reset_rejected", "Android could not reset local app data.", null)
                            }
                        } catch (_: RuntimeException) {
                            result.error("reset_unavailable", "Android could not reset local app data.", null)
                        }
                    }
                    call.method == "settingsDirectory" && call.arguments is Boolean -> {
                        // Only after opening repair and selecting Inspect.
                        val subdirectory = if (call.arguments == true) "app_flutter" else "cache"
                        result.success(File(applicationInfo.dataDir, subdirectory).path)
                    }
                    call.method == "storageInventoryRoots" && call.arguments == null -> {
                        val volumes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            getSystemService(StorageManager::class.java).storageVolumes
                                .filter { it.state == Environment.MEDIA_MOUNTED ||
                                    it.state == Environment.MEDIA_MOUNTED_READ_ONLY }
                                .mapNotNull { it.directory }
                        } else {
                            emptyList()
                        }
                        // Derive paths without getDir or getExternalFilesDir, which may
                        // create directories. Recovery still registers no path plugin.
                        val external = (volumes + Environment.getExternalStorageDirectory())
                            .map { File(it, "Android/data/$packageName").path }
                            .distinct()
                        result.success(listOf(applicationInfo.dataDir) + external)
                    }
                    call.method == "beginRecoveryMaintenance" && call.arguments == null -> {
                        val granted = !ownsMaintenance && maintenanceInUse.compareAndSet(false, true)
                        if (granted) ownsMaintenance = true
                        result.success(granted)
                    }
                    call.method == "endRecoveryMaintenance" && call.arguments == null -> {
                        if (ownsMaintenance) {
                            ownsMaintenance = false
                            maintenanceInUse.set(false)
                        }
                        result.success(null)
                    }
                    call.method == "pickRecoveryBackup" && call.arguments == null ->
                        documents.pick(result)
                    call.method == "readRecoveryBackup" && call.arguments == null ->
                        documents.read(result)
                    call.method == "closeRecoveryBackup" && call.arguments == null ->
                        documents.closeInput(result)
                    call.method == "saveRecoveryExport" -> documents.save(call.arguments, result)
                    call.method == "recoveryExportCache" && call.arguments == null ->
                        result.success(cacheDir.path)
                    call.method == "enableRecoveryVault" && call.arguments == null -> {
                        if (!secureStorageAttached) {
                            flutterEngine.plugins.add(
                                com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin()
                            )
                            secureStorageAttached = true
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    @Deprecated("Uses the Android document picker activity result.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!documents.onResult(requestCode, resultCode, data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun onDestroy() {
        documents.dispose()
        super.onDestroy()
        if (ownsMaintenance) android.os.Process.killProcess(android.os.Process.myPid())
    }

    companion object {
        private val maintenanceInUse = AtomicBoolean(false)
        const val DIAGNOSTIC = "webexlite.recovery.diagnostic"
        const val DATA_ACTION = "webexlite.recovery.dataAction"
    }
}

/** Starts the recovery UI only after Android has ended normal process work. */
class StartupRecoveryHandoffActivity : Activity() {
    private var sender: IBinder? = null
    private val deathRecipient = IBinder.DeathRecipient {
        runOnUiThread { showRecovery() }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val source = intent.extras?.getBinder(SENDER)
        if (source == null) {
            finish()
            return
        }
        sender = source
        try {
            source.linkToDeath(deathRecipient, 0)
        } catch (_: RemoteException) {
            // The normal process may already have exited before onCreate.
            showRecovery()
        }
    }

    override fun onDestroy() {
        sender?.let {
            if (it.isBinderAlive) it.unlinkToDeath(deathRecipient, 0)
        }
        super.onDestroy()
    }

    private fun showRecovery() {
        if (isFinishing || isDestroyed) return
        val recovery = Intent(this, StartupRecoveryActivity::class.java)
        recovery.putExtra(StartupRecoveryActivity.DIAGNOSTIC,
            intent.getStringExtra(StartupRecoveryActivity.DIAGNOSTIC))
        recovery.putExtra(StartupRecoveryActivity.DATA_ACTION,
            intent.getStringExtra(StartupRecoveryActivity.DATA_ACTION))
        startActivity(recovery)
        finish()
    }

    companion object {
        const val SENDER = "webexlite.recovery.sender"
    }
}
