import 'dart:async';

import 'package:awesome_notifications/awesome_notifications.dart' as awesome;
import 'package:awesome_notifications/awesome_notifications_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform_native.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';

import 'message_notifications_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('awesome_notifications');
  const workerChannel = MethodChannel('webexlite/message_alert_work');
  final calls = <MethodCall>[];
  const uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const otherUid = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  const eventId = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
  Map<String, dynamic>? initialAction;
  Completer<bool>? initialization;
  var appAllowsNotifications = true;
  late NativeNotificationPlatform platform;
  late MessageNotifications notifications;

  Map<String, String> payload(
          {String account = uid, int epoch = 2, String event = eventId}) =>
      {
        'version': '1',
        'roomId': fixture.roomId,
        'accountUid': account,
        'notificationEpoch': '$epoch',
        'eventId': event,
      };
  Map<String, dynamic> action(Map<String, String> data) => {
        'id': 42,
        'channelKey': 'basic_channel',
        'payload': data,
      };
  Future<void> tap(Map<String, String> data) => notificationActionReceived(
      awesome.ReceivedAction().fromMap(action(data)));

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AwesomeNotificationsPlatform.operatingSystem = 'android';
    AwesomeNotificationsPlatform.resetInstance();
    calls.clear();
    initialAction = null;
    initialization = null;
    appAllowsNotifications = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'getLocalTimeZoneIdentifier' || 'getUtcTimeZoneIdentifier' => 'UTC',
        'initialize' => initialization?.future ?? true,
        'getInitialAction' => initialAction,
        'isNotificationAllowed' => appAllowsNotifications,
        _ => true,
      };
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, (call) async {
      return call.method == 'reserve' ? 42 : null;
    });
    platform = NativeNotificationPlatform();
    notifications = MessageNotifications(platform: platform);
  });

  tearDown(() {
    notifications.endSession();
    notifications.dispose();
    debugDefaultTargetPlatformOverride = null;
    AwesomeNotificationsPlatform.resetInstance();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, null);
  });

  test(
      'Enable registers missing Messages through the plugin without an account',
      () async {
    final methods = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, (call) async {
      methods.add(call.method);
      if (call.method == 'enableNotificationChannels') {
        expect(call.arguments, isNull);
      }
      return switch (call.method) {
        'prepareNotificationChannels' => true,
        'enableNotificationChannels' => 'granted',
        _ => null,
      };
    });

    expect(await notifications.enable(), NotificationPermission.granted);
    expect(
        methods,
        containsAllInOrder([
          'prepareNotificationChannels',
          'enableNotificationChannels',
        ]));
    final registration =
        calls.singleWhere((call) => call.method == 'setNotificationChannel');
    expect(registration.arguments['channelKey'], 'basic_channel');
    expect(registration.arguments['channelName'], 'Messages');
    expect(calls.any((call) => call.method == 'requestNotifications'), isFalse);
  });

  test('Enable preserves an existing Messages channel and reports blocked',
      () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, (call) async {
      return switch (call.method) {
        'prepareNotificationChannels' => false,
        'enableNotificationChannels' => 'denied',
        _ => null,
      };
    });
    expect(await notifications.enable(), NotificationPermission.denied);
    expect(
        calls.any((call) => call.method == 'setNotificationChannel'), isFalse);
    expect(await platform.getPermission(), NotificationPermission.granted);
    appAllowsNotifications = false;
    expect(await notifications.enable(), NotificationPermission.denied);
    expect(await platform.getPermission(), NotificationPermission.denied);
  });

  test('Send Test submits on Messages without a signed-in account', () async {
    expect(await notifications.sendTest(), NotificationDelivery.submitted);
    final content = calls
        .singleWhere((call) => call.method == 'createNewNotification')
        .arguments['content'] as Map;
    expect(content['channelKey'], 'basic_channel');
  });

  test('Android message payload retains canonical target without a closure',
      () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    await notifications.handleEvent(fixture.event());
    final content = calls
        .lastWhere((call) => call.method == 'createNewNotification')
        .arguments['content'] as Map;
    final payload = content['payload'] as Map;
    expect(payload['roomId'], fixture.roomId);
    expect(payload['version'], '1');
    expect(payload['eventId'], isA<String>());
    expect(payload.keys, isNot(contains('token')));
  });

  test('initial cold intent survives the unbound startup detach', () async {
    initialAction = action(payload());
    await notifications.initialize();
    expect(notifications.pending, isNull);
    notifications.endSession();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    expect(notifications.pending?.roomId, fixture.roomId);
  });

  test('initial and listener deliveries navigate once after matching bind',
      () async {
    initialAction = action(payload());
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    final first = notifications.pending;
    expect(first?.roomId, fixture.roomId);
    notifications.consume(first!);
    await tap(payload());
    expect(notifications.pending, isNull);
  });

  test('another account detaches before the matching account becomes ready',
      () async {
    initialAction = action(payload());
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: otherUid, notificationEpoch: 2);
    expect(notifications.pending, isNull);
    notifications.endSession();
    expect(notifications.pending, isNull);
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    expect(notifications.pending?.roomId, fixture.roomId);
  });

  test('queued target cannot survive logout into a newer login epoch',
      () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: otherUid, notificationEpoch: 2);
    await tap(payload());
    expect(notifications.pending, isNull);
    notifications.endSession();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 4);
    expect(notifications.pending, isNull);
  });

  test(
      'explicit restore discard drops queued targets and retains deduplication',
      () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: otherUid, notificationEpoch: 2);
    await tap(payload());
    notifications.discardPendingIntents();
    notifications.endSession();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    expect(notifications.pending, isNull);
    await tap(payload());
    expect(notifications.pending, isNull);
  });

  test('explicit restore discard clears live pending navigation', () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    await tap(payload());
    expect(notifications.pending, isNotNull);
    notifications.discardPendingIntents();
    expect(notifications.pending, isNull);
  });

  test('logout and a newer login reject old targets', () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    await tap(payload());
    expect(notifications.pending, isNotNull);
    notifications.endSession();
    expect(notifications.pending, isNull);
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 4);
    await tap(payload(event: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'));
    expect(notifications.pending, isNull);
  });

  test('malformed or credential-bearing payloads never route', () async {
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2);
    for (final invalid in [
      {...payload(), 'version': '2'},
      {...payload(), 'roomId': fixture.roomUuid},
      {...payload(), 'accountUid': '../another-account'},
      {...payload(), 'notificationEpoch': '-1'},
      {...payload(), 'eventId': 'not-an-event'},
      {...payload(), 'accessToken': 'synthetic-should-be-rejected'},
    ]) {
      await tap(invalid);
      expect(notifications.pending, isNull);
      expect(NotificationTapPayload.parse(invalid), isNull);
    }
  });

  test('clear while initialization waits prevents an old show', () async {
    initialization = Completer<bool>();
    final showing = platform.show(RoutedNotificationContent(
      title: 'Synthetic room',
      body: 'Synthetic message',
      target: NotificationTapPayload.parse(payload())!,
    ));
    final clearing = platform.clear();
    initialization!.complete(true);
    expect(await showing, NotificationDelivery.failed);
    await clearing;
    expect(
        calls.where((call) => call.method == 'createNewNotification'), isEmpty);
  });

  test('Android clear targets Messages and leaves the native status card alone',
      () async {
    final native = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, (call) async {
      native.add(call.method);
      return null;
    });

    await platform.clear();

    expect(
        calls
            .where((call) => call.method == 'cancelNotificationsByChannelKey')
            .single
            .arguments,
        'basic_channel');
    expect(calls.map((call) => call.method),
        isNot(contains('cancelAllNotifications')));
    expect(native, contains('clearDisplayedChat'));
  });
}
