import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as lg;
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/services/android_message_alerts_native.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/widgets/message_composer.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';

class _ReleaseDefault extends lg.LogFilter {
  @override
  bool shouldLog(lg.LogEvent event) => false;
}

class _ComposerApi extends Fake implements WebexApis {
  bool confirm = true;

  @override
  Future<Map<String, dynamic>> postMessage(
          Map<String, dynamic> message) async =>
      {if (confirm) 'id': 'private-synthetic-message-id'};
}

class _LogPicker extends FilePicker {
  Uint8List? bytes;
  String? savedName;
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
    savedName = fileName;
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

  test('REST diagnostics log response previews without request details',
      () async {
    var debug = false;
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    final dio = createWebexRestDio(adapter: _DiagnosticAdapter());
    addTearDown(() => dio.close(force: true));

    Future<Response<dynamic>> request(String resource) => dio.post<dynamic>(
          '/$resource/private-resource',
          queryParameters: {'q': 'private-query'},
          options: Options(headers: {'Authorization': 'Bearer private-token'}),
          data: {'text': 'private-request'},
        );

    expect((await request('people')).data, {'text': 'private-body'});
    debug = true;
    expect((await request('messages')).data, {'text': 'private-body'});
    await expectLater(
        request('memberships'),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'HTTP status', 403)));
    await dio.get<dynamic>('https://private-host.invalid/v1/teams');
    debug = false;
    await request('rooms');
    final text = await logger.logFile.readAsString();

    expect(
        RegExp(r'apiMessages outcome=complete elapsedMs=\d+ status=200')
            .allMatches(text),
        hasLength(1));
    expect(
        RegExp(r'apiMemberships outcome=failed elapsedMs=\d+ status=403')
            .allMatches(text),
        hasLength(1));
    expect(text, contains('body={"text":"private-body"}'));
    expect(
        text,
        isNot(contains(RegExp(
            r'private-(resource|query|token|request|host)|apiPeople|apiRooms|apiTeams'))));
  });

  testWidgets('Settings toggles safe events and View Logs reads the file',
      (tester) async {
    final oldLogger = app.logger;
    final oldDebug = app.enableDebug;
    app.enableDebug = false;
    app.maxItems = 20;
    final logger = await tester
        .runAsync(() => createAppLogger(debugEnabled: () => app.enableDebug));
    app.logger = logger;
    addTearDown(() {
      logger!.dispose();
      app.logger = oldLogger;
      app.enableDebug = oldDebug;
    });

    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    final toggle = find.text('Enable app debug logs');
    await tester.scrollUntilVisible(toggle, 250,
        scrollable: find.byType(Scrollable).first);
    logAppDebug(AppDebugEvent.personSearchLookup, AppDebugOutcome.unavailable);
    await tester.tap(toggle);
    await tester.pump();
    expect(app.enableDebug, isTrue);
    await tester.runAsync(() async {
      logAppDebug(
          AppDebugEvent.personSearchDirectRoom, AppDebugOutcome.complete);
      logAppDebug(
          AppDebugEvent.messageSendFieldClear, AppDebugOutcome.complete);
      await Future<void>.delayed(Duration.zero);
    });
    await tester.tap(toggle);
    await tester.pump();
    expect(app.enableDebug, isFalse);
    logAppDebug(AppDebugEvent.personSearchRoute, AppDebugOutcome.submitted);

    final viewLogs = find.text('View Logs');
    await tester.ensureVisible(viewLogs);
    await tester.tap(viewLogs);
    await tester.pumpAndSettle();
    for (var frame = 0; frame < 5; frame++) {
      await tester.runAsync(() => logger!.logFile.readAsString());
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.textContaining('personSearchDirectRoom'), findsOneWidget);
    expect(find.textContaining('personSearchLookup'), findsNothing);
    expect(find.textContaining('personSearchRoute'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('send diagnostics are content-free and trace one subsequent edit',
      (tester) async {
    final logger = (await tester
        .runAsync(() => createAppLogger(debugEnabled: () => true)))!;
    addTearDown(logger.dispose);
    final api = _ComposerApi();
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: const MaterialApp(
        home: Scaffold(body: MessageComposer(roomId: 'private-synthetic-room')),
      ),
    ));
    final field = find.byKey(const ValueKey('message-draft'));
    final send = find.byTooltip('Send message');
    await tester.enterText(field, 'private-synthetic-draft');
    await tester.pump();
    await tester.tap(send);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'private-synthetic-new-draft');
    await tester.pump();
    await tester.enterText(field, 'private-synthetic-other-draft');
    await tester.pump();
    api.confirm = false;
    await tester.tap(send);
    await tester.pumpAndSettle();

    var text = '';
    for (var i = 0; i < 5; i++) {
      text = (await tester.runAsync(logger.logFile.readAsString))!;
      await tester.pump();
    }
    expect(text, contains('messageSendConfirmation outcome=complete'));
    expect(text, contains('messageSendConfirmation outcome=unavailable'));
    expect(text, contains('messageSendAccount outcome=matched'));
    expect(text, contains('messageSendTarget outcome=matched'));
    expect(text, contains('messageSendPayload outcome=matched'));
    expect(text, contains('messageSendStoredClear outcome=skipped'));
    expect(text, contains('messageSendFieldClear outcome=started'));
    expect(text, contains('messageSendFieldClear outcome=complete'));
    expect('messageDraftInputAfterClear'.allMatches(text), hasLength(1));
    expect(text, isNot(contains('private-synthetic')));
    await tester.pumpWidget(const SizedBox.shrink());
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
    logAndroidNotification('synthetic-private-event', {'result': 'failed'});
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
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    await logger.log('exported diagnostic');
    final picker = _LogPicker();
    FilePicker.platform = picker;
    await logger.exportLogs();
    final platform = defaultTargetPlatform.name.toLowerCase();
    expect(picker.savedName, startsWith('webexlite-logs-$platform-'));
    expect(picker.savedName, endsWith('.zip'));
    expect(picker.bytes, isNotNull);
    final archive = ZipDecoder().decodeBytes(picker.bytes!);
    expect(archive.map((entry) => entry.name), contains('app.log'));
    expect(String.fromCharCodes(archive.findFile('app.log')!.content),
        contains('exported diagnostic'));
  });
}

class _DiagnosticAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    return ResponseBody.fromString(
      '{"text":"private-body"}',
      options.uri.pathSegments.contains('memberships') ? 403 : 200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
