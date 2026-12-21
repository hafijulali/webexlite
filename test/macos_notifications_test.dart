import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_platform_macos.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';

import 'support/notification_test_fakes.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('webexlite/macos_notifications');
  final calls = <MethodCall>[];
  late MacosNotificationPlatform platform;
  var permission = 'granted';
  var accept = true;
  Future<dynamic> Function(MethodCall)? response;

  setUp(() {
    calls.clear();
    permission = 'granted';
    accept = true;
    response = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (response != null) return response!(call);
      return switch (call.method) {
        'initialize' => true,
        'permission' || 'requestPermission' => permission,
        'show' => accept,
        _ => null,
      };
    });
    platform = MacosNotificationPlatform();
  });
  tearDown(() async {
    await platform.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> click(Object token) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec()
                .encodeMethodCall(MethodCall('clicked', token)),
            (_) {});
  }

  test(
      'durable macOS target routes after adapter and coordinator reconstruction',
      () async {
    const uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    final target = NotificationTapPayload(
        roomId: fixture.roomId,
        accountUid: uid,
        notificationEpoch: 2,
        eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc');
    Object? persistedTarget;
    response = (call) async {
      switch (call.method) {
        case 'initialize':
          return true;
        case 'permission':
          return 'granted';
        case 'show':
          persistedTarget = (call.arguments as Map)['target'];
          return true;
        case 'takePendingActions':
          final captured = persistedTarget;
          persistedTarget = null;
          return [
            if (captured != null)
              {'id': 'webexlite.prior.1', 'target': captured}
          ];
        default:
          return null;
      }
    };
    await platform.initialize();
    await platform.show(RoutedNotificationContent(
        title: 'Synthetic space', body: 'Synthetic message', target: target));

    // Simulate losing every Dart closure while retaining OS notification data.
    platform = MacosNotificationPlatform();
    final notifications = MessageNotifications(platform: platform);
    addTearDown(() {
      notifications.endSession();
      notifications.dispose();
    });
    await notifications.initialize();
    notifications.endSession(); // Initial unbound account publication.
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2, ownPersonId: fixture.meId);
    expect(notifications.pending?.roomId, fixture.roomId);
    final initial = notifications.pending!;
    notifications.consume(initial);
    await click({'id': 'webexlite.prior.1', 'target': target.toMap()});
    expect(notifications.pending, isNull,
        reason: 'Initial and listener copies share the durable event UUID');
  });

  test('initialization does not prompt and permissions are explicit', () async {
    await platform.initialize();
    expect(
        calls.map((call) => call.method), ['initialize', 'takePendingActions']);
    expect(await platform.getPermission(), NotificationPermission.granted);
    permission = 'denied';
    expect(await platform.requestPermission(), NotificationPermission.denied);
  });

  test(
      'clear during initialization captures cold target before clearing OS items',
      () async {
    const uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    final target = NotificationTapPayload(
        roomId: fixture.roomId,
        accountUid: uid,
        notificationEpoch: 2,
        eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc');
    final ready = Completer<bool>();
    response = (call) async => switch (call.method) {
          'initialize' => ready.future,
          'takePendingActions' => [
              {'id': 'webexlite.cold.1', 'target': target.toMap()}
            ],
          _ => null,
        };
    final notifications = MessageNotifications(platform: platform);
    addTearDown(() {
      notifications.endSession();
      notifications.dispose();
    });
    final initializing = notifications.initialize();
    notifications.endSession();
    expect(calls.where((call) => call.method == 'clear'), isEmpty);
    ready.complete(true);
    await initializing;
    notifications.bind(fixture.NotificationApi(),
        accountUid: uid, notificationEpoch: 2, ownPersonId: fixture.meId);
    expect(notifications.pending?.roomId, fixture.roomId);
    await Future<void>.delayed(Duration.zero);
    final methods = calls.map((call) => call.method).toList();
    expect(methods.indexOf('takePendingActions'),
        lessThan(methods.indexOf('clear')));
  });

  test('malformed durable targets never fall back to a legacy callback',
      () async {
    await platform.initialize();
    var callbacks = 0;
    await platform.show(NotificationContent(
        title: 'Legacy', body: 'Synthetic', onClick: () => callbacks++));
    final id = (calls.last.arguments as Map)['id'];
    final targets = <NotificationTapPayload>[];
    platform.setIntentHandler(targets.add);
    final valid = NotificationTapPayload(
            roomId: fixture.roomId,
            accountUid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            notificationEpoch: 2,
            eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc')
        .toMap();
    for (final target in [
      {...valid, 'accessToken': 'synthetic-secret'},
      {...valid, 'notificationEpoch': '-1'},
      {...valid, 'roomId': 'not-a-room'},
      {...valid, 'accountUid': '../not-an-account'},
    ]) {
      await click({'id': id, 'target': target});
    }
    expect(targets, isEmpty);
    expect(callbacks, 0);
    await click(id as String);
    expect(callbacks, 1, reason: 'Valid legacy callbacks remain independent');
  });

  test('click invokes only the corresponding notification callback', () async {
    await platform.initialize();
    var first = 0;
    var second = 0;
    await platform.show(NotificationContent(
        title: 'First space', body: 'Message', onClick: () => first++));
    await platform.show(NotificationContent(
        title: 'Second space', body: 'Message', onClick: () => second++));
    final shown = calls.where((call) => call.method == 'show').toList();
    await click((shown.last.arguments as Map)['id'] as String);
    expect(first, 0);
    expect(second, 1);
    await click('unknown');
    expect(second, 1);
  });

  test('clear invalidates displayed callbacks across accounts', () async {
    await platform.initialize();
    var clicks = 0;
    await platform.show(NotificationContent(
        title: 'Old account', body: 'Message', onClick: () => clicks++));
    final token = (calls.last.arguments as Map)['id'] as String;
    await platform.clear();
    await click(token);
    expect(clicks, 0);
    expect(calls.last.method, 'clear');
  });

  test('failed native delivery never reports submission', () async {
    await platform.initialize();
    accept = false;
    expect(
        await platform
            .show(const NotificationContent(title: 'Space', body: 'Message')),
        NotificationDelivery.failed);
  });

  test('missing native plugin is unsupported and does not crash startup',
      () async {
    response = (_) async => throw MissingPluginException();
    await platform.initialize();
    expect(await platform.getPermission(), NotificationPermission.unsupported);
    expect(
        await platform
            .show(const NotificationContent(title: 'Space', body: 'Message')),
        NotificationDelivery.unsupported);
  });

  test('callback memory and displayed native notifications are bounded',
      () async {
    await platform.initialize();
    var clicks = 0;
    for (var index = 0; index < 65; index++) {
      await platform.show(NotificationContent(
          title: 'Space', body: 'Message', onClick: () => clicks++));
    }
    final shows = calls.where((call) => call.method == 'show').toList();
    final oldToken = (shows.first.arguments as Map)['id'] as String;
    expect(calls.where((call) => call.method == 'cancel'), hasLength(1));
    await click(oldToken);
    expect(clicks, 0);
  });

  test('clear during permission lookup prevents late notification creation',
      () async {
    await platform.initialize();
    final pending = Completer<String>();
    response =
        (call) async => call.method == 'permission' ? pending.future : null;
    final showing = platform
        .show(const NotificationContent(title: 'Old account', body: 'Message'));
    await Future<void>.delayed(Duration.zero);
    await platform.clear();
    pending.complete('granted');
    expect(await showing, NotificationDelivery.failed);
    expect(calls.where((call) => call.method == 'show'), isEmpty);
  });

  test('clear during native delivery cancels late acceptance and its click',
      () async {
    await platform.initialize();
    final pending = Completer<bool>();
    response = (call) async => switch (call.method) {
          'permission' => 'granted',
          'show' => pending.future,
          _ => null,
        };
    var clicks = 0;
    final showing = platform.show(NotificationContent(
        title: 'Old account', body: 'Message', onClick: () => clicks++));
    await Future<void>.delayed(Duration.zero);
    final token = (calls.last.arguments as Map)['id'] as String;
    await platform.clear();
    pending.complete(true);
    expect(await showing, NotificationDelivery.failed);
    expect(calls.last.method, 'cancel');
    expect(calls.last.arguments, token);
    await click(token);
    expect(clicks, 0);
  });
}
