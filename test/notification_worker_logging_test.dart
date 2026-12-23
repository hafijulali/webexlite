import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/apple_message_alerts_native.dart';

class _LogPicker extends FilePicker {
  Uint8List? bytes;
  @override
  Future<String?> saveFile(
      {String? dialogTitle,
      String? fileName,
      String? initialDirectory,
      FileType type = FileType.any,
      List<String>? allowedExtensions,
      Uint8List? bytes,
      bool lockParentWindow = false}) async {
    this.bytes = bytes;
    return '/selected/logs.zip';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('worker-history-test-');
    messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test(
      'iOS background bridge receives a sanitized terminal result before finish',
      () async {
    const worker = MethodChannel('webexlite/apple_message_alert_run_v1');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(worker, (call) async {
      calls.add(call);
      return call.method == 'remaining' ? 10000 : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(worker, null));

    await runAppleMessageAlertWorker();

    expect(calls.map((call) => call.method),
        ['remaining', 'start', 'activity', 'finish']);
    expect(calls[2].arguments, 'skip:authority_unavailable');
    expect(calls.last.arguments, 'stopped');
  });

  test('reopening and exporting read only bounded, sanitized worker history',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final native = File('${directory.path}/notification-worker-native.tsv');
    // A headless writer completed these records before the app logger existed.
    await native.writeAsString(
      '1797984000000\tUTC\tandroid_workmanager\tscheduler\tstart\t0\tinvoked\n'
      '1797984000250\tUTC\tandroid_workmanager\tscheduler\tskip\t250\taccount_unavailable\n'
      '1797984000251\tUTC\tandroid_workmanager\tscheduler\tfailure\t42\tsynthetic-private-data\n',
      flush: true,
    );

    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    recordForegroundAlertWorker('start', 'invoked');
    recordForegroundAlertWorker('skip', 'permission_denied', Stopwatch());
    recordForegroundAlertWorker(
        'failure', 'synthetic-private-data', Stopwatch());
    await logger.ready;
    final viewer = await logger.logFile.readAsString();
    final entry = '[2026-12-23T00:00:00.250Z] [INFO] [Notification worker] '
        'worker=android_workmanager trigger=scheduler phase=end outcome=skip '
        'duration_ms=250 reason=account_unavailable';
    expect(viewer, contains(entry));
    expect(viewer, contains('reason=permission_denied'));
    expect(viewer, isNot(contains('synthetic-private-data')));

    final picker = _LogPicker();
    FilePicker.platform = picker;
    await logger.exportLogs();
    final zip = ZipDecoder().decodeBytes(picker.bytes!);
    final exported =
        String.fromCharCodes(zip.findFile('notification-worker.log')!.content);
    expect(exported, contains(entry));
    expect(exported, contains('reason=permission_denied'));
    expect(exported, isNot(contains('synthetic-private-data')));
    expect(String.fromCharCodes(zip.findFile('app.log')!.content),
        contains('Application logging ready'));

    final reopened = await createAppLogger(debugEnabled: () => false);
    addTearDown(reopened.dispose);
    await reopened.ready;
    final afterReopen = await reopened.logFile.readAsLines();
    expect(afterReopen.where((line) => line == entry), hasLength(1));
  });
}
