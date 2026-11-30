import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';

import 'support/notification_test_fakes.dart' as fixture;

void main() {
  late fixture.NotificationApi api;
  late fixture.FakeNotificationPlatform platform;
  late ChatNotificationPreferences preferences;
  late MessageNotifications notifications;

  void configure() {
    final storage = <String, Object>{};
    preferences = ChatNotificationPreferences(
        read: (key) => storage[key],
        write: (key, value) async => storage[key] = value);
    api = fixture.NotificationApi();
    platform = fixture.FakeNotificationPlatform();
    notifications =
        MessageNotifications(platform: platform, preferences: preferences)
          ..bind(api);
  }

  setUp(configure);
  tearDown(() {
    notifications.endSession();
    notifications.dispose();
    preferences.dispose();
  });
  void configureInWidgetZone() {
    notifications.endSession();
    notifications.dispose();
    preferences.dispose();
    configure();
  }

  test('Mercury incoming delivery respects global disabled', () async {
    await preferences.setGlobalEnabled(fixture.meId, false);
    await notifications.handleEvent(fixture.event());
    expect(platform.shown, isEmpty);
  });

  test('explicit enabled room delivers under global disabled', () async {
    await preferences.setGlobalEnabled(fixture.meId, false);
    await preferences.setRoomEnabled(fixture.meId, fixture.roomId, true);
    await notifications.handleEvent(fixture.event());
    expect(platform.shown, hasLength(1));
  });

  test('another account preferences never mute the verified incoming account',
      () async {
    await preferences.setGlobalEnabled(fixture.otherId, false);
    await preferences.setRoomEnabled(fixture.otherId, fixture.roomId, false);
    await notifications.handleEvent(fixture.event());
    expect(platform.shown, hasLength(1));
  });

  test('room muted during REST await is suppressed before platform submission',
      () async {
    api.pendingMessage = Completer();
    final delivery = notifications.handleEvent(fixture.event());
    await Future<void>.delayed(Duration.zero);
    await preferences.setRoomEnabled(fixture.meId, fixture.roomId, false);
    api.pendingMessage!.complete({
      'id': fixture.messageId,
      'roomId': fixture.roomId,
      'personId': fixture.otherId,
      'text': 'verified incoming'
    });
    await delivery;
    expect(platform.shown, isEmpty);
  });

  test('queued incoming work rechecks preferences after earlier platform await',
      () async {
    platform.pendingDelivery = Completer();
    final first = notifications.sendTest();
    await Future<void>.delayed(Duration.zero);
    final incoming = notifications.handleEvent(fixture.event());
    await Future<void>.delayed(Duration.zero);
    await preferences.setGlobalEnabled(fixture.meId, false);
    platform.pendingDelivery!.complete(NotificationDelivery.submitted);
    await Future.wait([first, incoming]);
    expect(platform.shown, hasLength(1),
        reason: 'Only explicit test bypasses mute');
  });

  test('Send Test deliberately bypasses content preferences', () async {
    await preferences.setGlobalEnabled(fixture.meId, false);
    expect(await notifications.sendTest(), NotificationDelivery.submitted);
    expect(platform.shown, hasLength(1));
  });

  testWidgets('REST fallback shares the account and room preference gate',
      (tester) async {
    configureInWidgetZone();
    await preferences.setRoomEnabled(fixture.meId, fixture.roomId, false);
    final created = DateTime.now().toUtc().add(const Duration(seconds: 2));
    api.roomList = {
      'items': [
        {'id': fixture.roomId, 'lastActivity': created.toIso8601String()}
      ]
    };
    api.messageList = {
      'items': [
        {
          'id': fixture.messageId,
          'roomId': fixture.roomId,
          'personId': fixture.otherId,
          'created': created.toIso8601String()
        }
      ]
    };
    notifications.startRestFallback(api);
    await tester.pump();
    expect(api.messageRequests, 1);
    expect(platform.shown, isEmpty);
    notifications.endSession();
  });

  testWidgets('REST fallback requested before bind starts after matching bind',
      (tester) async {
    configureInWidgetZone();
    notifications.endSession();
    notifications.startRestFallback(api);
    notifications.bind(api);
    await tester.pump();
    expect(api.roomLists, 1);
    notifications.endSession();
  });

  testWidgets('logout cancels a pending before-bind fallback request',
      (tester) async {
    configureInWidgetZone();
    notifications.endSession();
    notifications.startRestFallback(api);
    notifications.endSession();
    notifications.bind(api);
    await tester.pump();
    expect(api.roomLists, 0);
    notifications.endSession();
  });

  testWidgets('nonmatching bind drops pending fallback and cannot revive it',
      (tester) async {
    configureInWidgetZone();
    notifications.endSession();
    notifications.startRestFallback(api);
    notifications.bind(fixture.NotificationApi());
    notifications.bind(api);
    await tester.pump();
    expect(api.roomLists, 0);
    notifications.endSession();
  });
}
