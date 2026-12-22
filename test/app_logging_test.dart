import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as lg;
import 'package:packer/logging/file_logger.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/app_logging.dart';

class _ReleaseDefault extends lg.LogFilter {
  @override
  bool shouldLog(lg.LogEvent event) => false;
}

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
  late Directory directory;
  late lg.LogFilter Function() previousFilter;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webexlite-logs-test-');
    previousFilter = lg.Logger.defaultFilter;
    // Reproduce the package's assertion-disabled, release-mode default.
    lg.Logger.defaultFilter = () => _ReleaseDefault();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => directory.path);
  });
  tearDown(() async {
    lg.Logger.defaultFilter = previousFilter;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('release initialization creates a readable log before returning',
      () async {
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    expect(await logger.logFile.exists(), isTrue);
    expect(await logger.logFile.readAsString(),
        contains('Application logging ready'));
  });

  test('release diagnostics remain available and debug is explicit opt-in',
      () async {
    var debug = false;
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    await logger.warn('notification unavailable');
    await logger.error('attachment unavailable');
    await logger.debug('hidden debug detail');
    var text = await logger.logFile.readAsString();
    expect(text, contains('notification unavailable'));
    expect(text, contains('attachment unavailable'));
    expect(text, isNot(contains('hidden debug detail')));
    debug = true;
    await logger.debug('enabled debug detail');
    text = await logger.logFile.readAsString();
    expect(text, contains('enabled debug detail'));
    debug = false;
    await logger.debug('disabled again');
    expect(
        await logger.logFile.readAsString(), isNot(contains('disabled again')));
  });

  test('Android notification outcomes persist without exposing bridge data',
      () async {
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const worker = MethodChannel('webexlite/message_alert_work');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(worker, (_) async => null);
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      worker.setMethodCallHandler(null);
      messenger.setMockMethodCallHandler(worker, null);
    });
    initializeAndroidAlerts((_) {});
    await messenger.handlePlatformMessage(
      worker.name,
      const StandardMethodCodec()
          .encodeMethodCall(const MethodCall('notificationReport', {
        'event': 'enable',
        'result': 'messages_blocked',
        'app': 'allowed',
        'messages': 'blocked',
        'background': 'allowed',
        'card': 'messages_unavailable',
        'id': 'synthetic-private-id',
      })),
      (_) {},
    );
    logAndroidNotification('test', {'result': 'submitted'});
    logAndroidNotification('messages', {'result': 'deduplicated'});
    logAndroidNotification(
        'settings_return', {'result': 'synthetic-private-error'});
    await Future<void>.delayed(Duration.zero);
    final contents = await logger.logFile.readAsString();
    expect(
        contents,
        contains(
            'enable result=messages_blocked card=messages_unavailable app=allowed messages=blocked background=allowed'));
    expect(contents, contains('test result=submitted'));
    expect(contents, contains('messages result=deduplicated'));
    expect(contents, contains('settings_return result=unknown'));
    expect(contents, isNot(contains('synthetic-private')));
  });

  test(
      'Android enrollment logs failures and successful scheduling once per outcome',
      () async {
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const worker = MethodChannel('webexlite/message_alert_work');
    const vault = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(worker, null);
      messenger.setMockMethodCallHandler(vault, null);
    });
    var failWrite = false;
    var failDelete = false;
    var failSchedule = false;
    var failFence = false;
    var refuseActivation = false;
    var callsToSchedule = 0;
    messenger.setMockMethodCallHandler(vault, (call) async {
      if ((failWrite && call.method == 'write') ||
          (failDelete && call.method == 'delete')) {
        throw PlatformException(
            code: 'synthetic', message: 'synthetic-secret-error');
      }
      return null;
    });
    messenger.setMockMethodCallHandler(worker, (call) async {
      switch (call.method) {
        case 'pause':
          return !failFence;
        case 'disable':
          return true;
        case 'activate':
          return refuseActivation ? null : 'synthetic-secret-scope';
        case 'schedule':
          callsToSchedule++;
          if (failSchedule) {
            throw PlatformException(
                code: 'synthetic', message: 'synthetic-secret-error');
          }
          return {'job': 'registered', 'card': 'lease_expired'};
      }
      return null;
    });
    final account = AccountRecord(
      uid: 'e23b32cc-347a-42d9-9c03-12626625a0eb',
      userId: 'synthetic-secret-user',
      token: Token(
          accessToken: 'synthetic-secret-token',
          refreshToken: 'synthetic-refresh',
          expiresIn: DateTime.utc(2025)),
    );
    await publishAndroidAlertAccount(null, {});
    await publishAndroidAlertAccount(null, {}, preferencesUnavailable: true);
    await publishAndroidAlertAccount(null, {},
        unavailableReason: 'legacy_session');
    await publishAndroidAlertAccount(null, {},
        unavailableReason: 'account_context_mismatch');
    await publishAndroidAlertAccount(null, {},
        unavailableReason: 'restore_recovery_required');
    await publishAndroidAlertAccount(account, {'enabled': false});
    failDelete = true;
    await publishAndroidAlertAccount(null, {});
    failFence = true;
    await publishAndroidAlertAccount(account, {});
    failFence = false;
    refuseActivation = true;
    await publishAndroidAlertAccount(account, {});
    refuseActivation = false;
    failWrite = true;
    await publishAndroidAlertAccount(account, {});
    expect(callsToSchedule, 0);
    failWrite = false;
    failSchedule = true;
    await publishAndroidAlertAccount(account, {});
    failSchedule = false;
    await publishAndroidAlertAccount(account, {});
    await publishAndroidAlertAccount(account, {});
    await Future<void>.delayed(Duration.zero);
    final contents = await logger.logFile.readAsString();
    for (final reason in [
      'account_unavailable',
      'preferences_unavailable',
      'legacy_session',
      'account_context_mismatch',
      'restore_recovery_required',
      'alerts_disabled',
      'lease_clear_failed',
      'authority_pause_failed',
      'authority_activate_failed',
      'lease_write_failed',
      'schedule_bridge_failed'
    ]) {
      expect(contents, contains('job=$reason card=not_scheduled'));
    }
    expect(RegExp('job=registered card=lease_expired').allMatches(contents),
        hasLength(1));
    expect(contents, isNot(contains('synthetic-secret')));
  });

  test(
      'log export reads the logs subdirectory rather than exporting an empty ZIP',
      () async {
    lg.Logger.defaultFilter = () => lg.ProductionFilter();
    final logger = FileLogger();
    addTearDown(logger.dispose);
    await logger.log('exported diagnostic');
    final picker = _LogPicker();
    FilePicker.platform = picker;
    await logger.exportLogs();
    expect(picker.bytes, isNotNull);
    final archive = ZipDecoder().decodeBytes(picker.bytes!);
    expect(archive.map((entry) => entry.name), contains('app.log'));
    expect(String.fromCharCodes(archive.findFile('app.log')!.content),
        contains('exported diagnostic'));
  });
}
