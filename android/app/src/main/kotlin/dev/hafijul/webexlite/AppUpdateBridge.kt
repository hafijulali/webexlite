package dev.hafijul.webexlite

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.file.Files

/** No installation is silent: Android always owns the final confirmation. */
class AppUpdateBridge(private val activity: Activity) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "installVerifiedApk") {
            result.notImplemented()
            return
        }
        try {
            val path = call.argument<String>("path") ?: error("missing_path")
            val input = File(path).absoluteFile
            val root = File(activity.cacheDir, "updates").canonicalFile
            val apk = input.canonicalFile
            // A direct regular child only; no symlink, traversal, or broad provider root.
            check(input.path == apk.path && apk.parentFile == root && apk.isFile)
            check(apk.extension == "apk" && apk.length() in 1..(256L * 1024 * 1024))
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                check(!Files.isSymbolicLink(input.toPath()))
            }
            val manager = activity.packageManager
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                PackageManager.GET_SIGNING_CERTIFICATES
            } else {
                @Suppress("DEPRECATION")
                PackageManager.GET_SIGNATURES
            }
            @Suppress("DEPRECATION")
            val archive = manager.getPackageArchiveInfo(apk.path, flags) ?: error("invalid_apk")
            @Suppress("DEPRECATION")
            val installed = manager.getPackageInfo(activity.packageName, flags)
            check(archive.packageName == activity.packageName)
            check(versionCode(archive) > versionCode(installed))
            val expectedVersion = call.argument<String>("expectedVersion")
            if (expectedVersion != null) {
                check(archive.versionName == expectedVersion.removePrefix("v").substringBefore('+'))
            }
            val currentSigners = signers(installed)
            val updateSigners = signers(archive)
            check(currentSigners.isNotEmpty() && currentSigners == updateSigners)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !manager.canRequestPackageInstalls()) {
                activity.startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${activity.packageName}")))
                result.success("permissionRequired")
                return
            }
            val content = FileProvider.getUriForFile(activity,
                "${activity.packageName}.app_updates", apk)
            val install = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(content, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(install)
            result.success("installerOpened")
        } catch (_: Exception) {
            // Never include paths, URI query parameters, or underlying exceptions.
            result.error("update_rejected", "Android could not verify or open this update.", null)
        }
    }

    private fun versionCode(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode
        else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }

    private fun signers(info: PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            info.signatures
        }
        return signatures?.map { signature -> signature.toCharsString() }?.toSet() ?: emptySet()
    }
}
