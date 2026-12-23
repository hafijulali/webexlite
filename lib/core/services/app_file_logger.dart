import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:packer/logging/file_logger.dart';
import 'package:path_provider/path_provider.dart';

import 'export_zip_name.dart';
import 'notification_worker_activity.dart';

// Packer's export method fixes the suggested name to logs.zip. Mirror its
// archive selection and save behavior for the app-specific suggested name.
class AppFileLogger extends FileLogger {
  AppFileLogger({required super.debugEnabled});

  File? _viewerSnapshot;
  Future<void>? _viewerRefresh;

  @override
  File get logFile => _viewerSnapshot ?? super.logFile;

  int get activeLogBytes => super.logFile.lengthSync();

  @override
  Future<void> get ready => _viewerRefresh ??=
      _prepareViewer().whenComplete(() => _viewerRefresh = null);

  String get _support => super.logFile.parent.parent.path;
  File get _foreground => File('$_support/notification-worker-foreground.tsv');

  File? get _native {
    return switch (defaultTargetPlatform) {
      TargetPlatform.android =>
        File('$_support/notification-worker-native.tsv'),
      TargetPlatform.iOS =>
        File('$_support/MessageAlertsV1/notification-worker-native.tsv'),
      TargetPlatform.linux => _linuxJournal(),
      _ => null,
    };
  }

  File? _linuxJournal() {
    final data = Platform.environment['XDG_DATA_HOME'];
    final home = Platform.environment['HOME'];
    final base = data != null && data.startsWith('/')
        ? data
        : home == null
            ? null
            : '$home/.local/share';
    return base == null
        ? null
        : File('$base/webexlite-managed/alerts/notification-worker-native.tsv');
  }

  String _workerHistory() {
    final native = _native;
    final records = [
      ...readNotificationWorkerJournal(_foreground),
      if (native != null) ...readNotificationWorkerJournal(native),
    ]..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return records
        .map((record) => '${notificationWorkerLogLine(record)}\n')
        .join();
  }

  Future<void> _prepareViewer() async {
    await super.ready;
    if (kIsWeb) return;
    final history = _workerHistory();
    _viewerSnapshot = null;
    if (history.isEmpty) return;

    final app = super.logFile;
    final snapshot = File('$_support/.notification-log-view');
    final temporary = File('${snapshot.path}.tmp');
    try {
      final length = await app.length();
      final output = temporary.openWrite();
      try {
        await output.addStream(app.openRead(0, length));
        output.write(history);
      } finally {
        await output.close();
      }
      _viewerSnapshot = await temporary.rename(snapshot.path);
    } on FileSystemException {
      // The normal application log remains available if a snapshot cannot be made.
    }
  }

  @override
  Future<String> exportLogs() async {
    await super.ready;
    final archive = Archive();
    if (kIsWeb) {
      final bytes = utf8.encode(memoryLogs.join('\n'));
      if (bytes.isNotEmpty) {
        archive.addFile(ArchiveFile('app.log', bytes.length, bytes));
      }
    } else {
      final support = await getApplicationSupportDirectory();
      final directory = Directory('${support.path}/logs');
      if (await directory.exists()) {
        await for (final entity in directory.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (!RegExp(r'^app(?:\.[0-9]+)?\.log(?:\.gz)?$').hasMatch(name)) {
            continue;
          }
          final bytes = await entity.readAsBytes();
          archive.addFile(ArchiveFile(name, bytes.length, bytes));
        }
      }
    }
    if (!kIsWeb) {
      final worker = utf8.encode(_workerHistory());
      if (worker.isNotEmpty) {
        archive.addFile(
            ArchiveFile('notification-worker.log', worker.length, worker));
      }
    }
    if (archive.isEmpty) return 'No logs available to export.';
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save Logs',
        fileName: exportZipName('logs'),
        type: FileType.custom,
        allowedExtensions: ['zip'],
        bytes: Uint8List.fromList(ZipEncoder().encode(archive)),
      );
      if (kIsWeb) return 'Log download started.';
      return path == null ? 'Export canceled.' : 'Logs exported to: $path';
    } catch (_) {
      return 'Could not export logs. Try again.';
    }
  }

  void recordForeground(String outcome, String reason, [Stopwatch? clock]) {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final duration = clock?.elapsedMilliseconds ?? 0;
    final record = parseNotificationWorkerRecord(
      '$timestamp\tUTC\tforeground_alerts\trest_fallback\t$outcome\t$duration\t$reason',
    );
    if (record == null) return;
    if (kIsWeb) {
      unawaited(
          log(notificationWorkerLogLine(record)).catchError((Object _) {}));
    } else {
      appendForegroundWorkerRecord(_foreground, record);
    }
  }
}
