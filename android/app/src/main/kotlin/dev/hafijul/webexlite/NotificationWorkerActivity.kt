package dev.hafijul.webexlite

import android.content.Context
import android.os.SystemClock
import java.io.File
import java.io.FileOutputStream

internal class NotificationWorkerActivity(
    private val context: Context,
    private val worker: String,
    private val trigger: String
) {
    private val started = SystemClock.elapsedRealtime()
    private var ended = false

    init { record("start", "invoked", 0) }

    fun end(outcome: String, reason: String) {
        if (ended) return
        ended = true
        record(outcome, reason, SystemClock.elapsedRealtime() - started)
    }

    private fun record(outcome: String, reason: String, duration: Long) {
        val line = "${System.currentTimeMillis()}\tUTC\t$worker\t$trigger\t$outcome\t$duration\t$reason"
        synchronized(lock) {
            runCatching {
                val journal = File(context.filesDir, "notification-worker-native.tsv")
                val temporary = File(context.filesDir, "${journal.name}.tmp")
                val existing = if (journal.isFile && journal.length() <= 32768) {
                    journal.readLines().takeLast(255)
                } else emptyList()
                FileOutputStream(temporary).use { output ->
                    output.write((existing + line).joinToString("\n", postfix = "\n").toByteArray())
                    output.fd.sync()
                }
                temporary.renameTo(journal)
            }
        }
    }

    companion object {
        private val lock = Any()

        // Only exact Dart worker terminal codes may cross into the journal.
        val scanResults = setOf(
            "complete:scan_complete", "complete:continuation",
            "skip:authority_unavailable", "skip:server_defer", "skip:poll_interval",
            "skip:lease_unavailable", "skip:invalid_identity", "skip:authorization_rejected",
            "skip:alerts_disabled", "retry:rate_limited", "retry:transport",
            "timeout:scan_timeout", "timeout:request_timeout", "failure:scan_failed"
        )
    }
}
