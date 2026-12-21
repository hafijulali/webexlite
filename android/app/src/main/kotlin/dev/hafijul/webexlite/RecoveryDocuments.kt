package dev.hafijul.webexlite

import android.app.Activity
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream
import java.util.concurrent.Executors

internal class RecoveryDocuments(private val activity: Activity) {
    private var picker: MethodChannel.Result? = null
    private var export: File? = null
    private var input: InputStream? = null
    private val io = Executors.newSingleThreadExecutor()

    fun pick(result: MethodChannel.Result) = launch(
        Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*"), result, null
    )

    fun save(argument: Any?, result: MethodChannel.Result) {
        val file = (argument as? String)?.let { File(it).canonicalFile }
        val cache = activity.cacheDir.canonicalFile
        if (file == null || file.parentFile?.parentFile != cache ||
            file.parentFile?.name?.startsWith("webexlite-recovery-") != true ||
            file.name != "export.wlx" || !file.isFile
        ) {
            result.error("invalid_export", "Encrypted export is unavailable.", null)
            return
        }
        launch(
            Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/octet-stream")
                .putExtra(Intent.EXTRA_TITLE, "webexlite-recovery.wlx"),
            result, file
        )
    }

    private fun launch(intent: Intent, result: MethodChannel.Result, file: File?) {
        if (picker != null) {
            result.error("picker_busy", "A document picker is already open.", null)
            return
        }
        picker = result
        export = file
        try {
            activity.startActivityForResult(intent.addCategory(Intent.CATEGORY_OPENABLE)
                .putExtra(Intent.EXTRA_LOCAL_ONLY, true), REQUEST)
        } catch (_: RuntimeException) {
            picker = null
            export = null
            result.error("picker_unavailable", "Android local document picker is unavailable.", null)
        }
    }

    fun onResult(request: Int, code: Int, data: Intent?): Boolean {
        if (request != REQUEST) return false
        val result = picker ?: return true
        val file = export
        val uri = data?.data
        if (code != Activity.RESULT_OK || uri == null) {
            picker = null
            export = null
            result.success(false)
            return true
        }
        if (!isLocal(uri)) {
            picker = null
            export = null
            result.error("local_file_required", "Choose a local file in Downloads or device storage.", null)
            return true
        }
        io.execute {
            try {
                if (file == null) {
                    input?.close()
                    input = activity.contentResolver.openInputStream(uri)
                        ?: error("Unavailable input")
                } else {
                    val out = activity.contentResolver.openOutputStream(uri, "w")
                        ?: error("Unavailable output")
                    out.use { target -> file.inputStream().use { it.copyTo(target) } }
                }
                finish(result, true)
            } catch (_: Exception) {
                finish(result, null)
            }
        }
        return true
    }

    private fun finish(result: MethodChannel.Result, ok: Boolean?) {
        activity.runOnUiThread {
            picker = null
            export = null
            if (ok != null) result.success(ok)
            else result.error("document_io", "Document operation failed. An export destination may be incomplete.", null)
        }
    }

    fun read(result: MethodChannel.Result) = io.execute {
        try {
            val buffer = ByteArray(256 * 1024)
            val count = input?.read(buffer) ?: error("No open document")
            activity.runOnUiThread { result.success(if (count < 0) null else buffer.copyOf(count)) }
        } catch (_: Exception) {
            activity.runOnUiThread { result.error("document_read", "Selected backup could not be read.", null) }
        }
    }

    fun closeInput(result: MethodChannel.Result?) = io.execute {
        try {
            input?.close()
        } catch (_: Exception) {
        } finally {
            input = null
            if (result != null) activity.runOnUiThread { result.success(null) }
        }
    }

    fun dispose() {
        closeInput(null)
        io.shutdown()
    }

    private fun isLocal(uri: Uri): Boolean =
        uri.scheme == "content" && uri.authority in setOf(
            "com.android.externalstorage.documents",
            "com.android.providers.downloads.documents"
        )

    companion object {
        private const val REQUEST = 16041
    }
}
