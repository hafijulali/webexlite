import 'dart:convert';
import 'dart:io';

const _retainedRecords = 256;
const _maxBytes = 32768;

const _workers = {
  'android_foreground/service',
  'android_service_scan/service',
  'android_workmanager/scheduler',
  'ios_app_refresh/scheduler',
  'linux_alert_worker/systemd_timer',
  'foreground_alerts/rest_fallback',
};
const _outcomes = {
  'start',
  'complete',
  'skip',
  'retry',
  'timeout',
  'failure',
};
const _reasons = {
  'invoked',
  'scan_complete',
  'continuation',
  'worker_result',
  'worker_timeout',
  'platform_timeout',
  'scan_timeout',
  'request_timeout',
  'transport',
  'rate_limited',
  'scan_failed',
  'account_unavailable',
  'alerts_disabled',
  'authority_unavailable',
  'server_defer',
  'poll_interval',
  'lease_unavailable',
  'invalid_identity',
  'authorization_rejected',
  'startup_suspended',
  'user_stopped',
  'other_owner',
  'scan_busy',
  'no_scope',
  'lease_rejected',
  'lease_expired',
  'messages_unavailable',
  'app_blocked',
  'background_blocked',
  'foreground',
  'permission_denied',
  'service_destroyed',
  'service_stopped',
  'promotion_failed',
  'engine_failed',
  'interrupted',
  'scheduler_unavailable',
  'no_graphical_session',
  'portal_unavailable',
  'invalid_response',
  'room_retry',
};

/// Private journals use UTC epoch milliseconds and fixed vocabulary only.
/// Each writer owns its own atomically replaced file.
typedef NotificationWorkerRecord = ({
  int timestamp,
  String worker,
  String trigger,
  String outcome,
  int duration,
  String reason,
});

NotificationWorkerRecord? parseNotificationWorkerRecord(String line) {
  final fields = line.split('\t');
  if (fields.length != 7 ||
      fields[1] != 'UTC' ||
      !_workers.contains('${fields[2]}/${fields[3]}') ||
      !_outcomes.contains(fields[4]) ||
      !_reasons.contains(fields[6])) {
    return null;
  }
  final timestamp = int.tryParse(fields[0]);
  final duration = int.tryParse(fields[5]);
  if (timestamp == null ||
      timestamp <= 0 ||
      timestamp > 253402300799999 ||
      duration == null ||
      duration < 0 ||
      duration > 315360000000 ||
      (fields[4] == 'start' && duration != 0)) {
    return null;
  }
  return (
    timestamp: timestamp,
    worker: fields[2],
    trigger: fields[3],
    outcome: fields[4],
    duration: duration,
    reason: fields[6]
  );
}

String notificationWorkerLogLine(NotificationWorkerRecord record) {
  final timestamp =
      DateTime.fromMillisecondsSinceEpoch(record.timestamp, isUtc: true);
  final phase = record.outcome == 'start' ? 'start' : 'end';
  return '[${timestamp.toIso8601String()}] [INFO] [Notification worker] '
      'worker=${record.worker} trigger=${record.trigger} phase=$phase '
      'outcome=${record.outcome} duration_ms=${record.duration} '
      'reason=${record.reason}';
}

List<NotificationWorkerRecord> readNotificationWorkerJournal(File file) {
  try {
    // Read from one open inode so an atomic replacement cannot race validation.
    final input = file.openSync();
    try {
      final bytes = input.readSync(_maxBytes + 1);
      if (bytes.length > _maxBytes) return const [];
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!text.endsWith('\n')) return const [];
      return const LineSplitter()
          .convert(text)
          .reversed
          .take(_retainedRecords)
          .map(parseNotificationWorkerRecord)
          .nonNulls
          .toList()
          .reversed
          .toList();
    } finally {
      input.closeSync();
    }
  } on FileSystemException {
    return const [];
  }
}

void appendForegroundWorkerRecord(File file, NotificationWorkerRecord record) {
  // The existing application writer lock covers this file. These synchronous
  // operations serialize writes within the UI isolate as well.
  final records = readNotificationWorkerJournal(file).toList()..add(record);
  final temporary = File('${file.path}.tmp');
  try {
    temporary.writeAsStringSync(
      records.reversed
          .take(_retainedRecords)
          .toList()
          .reversed
          .map((event) =>
              '${event.timestamp}\tUTC\t${event.worker}\t${event.trigger}\t'
              '${event.outcome}\t${event.duration}\t${event.reason}\n')
          .join(),
      flush: true,
    );
    temporary.renameSync(file.path);
  } on FileSystemException {
    // Diagnostics must never alter delivery or scheduling.
  }
}
