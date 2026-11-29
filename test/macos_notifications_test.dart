import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_platform_macos.dart';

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

  Future<void> click(String token) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec()
                .encodeMethodCall(MethodCall('clicked', token)),
            (_) {});
  }

  test('initialization does not prompt and permissions are explicit', () async {
    await platform.initialize();
    expect(calls.map((call) => call.method), ['initialize']);
    expect(await platform.getPermission(), NotificationPermission.granted);
    permission = 'denied';
    expect(await platform.requestPermission(), NotificationPermission.denied);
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
