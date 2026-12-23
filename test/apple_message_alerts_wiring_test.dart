import 'package:awesome_notifications/awesome_notifications_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_platform_native.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';
import 'package:webexlite/main.dart' as entry;

import 'message_notifications_test.dart' as fixture;

const _ui = MethodChannel('webexlite/apple_message_alert_ui_v1');
const _run = MethodChannel('webexlite/apple_message_alert_run_v1');
const _plugin = MethodChannel('awesome_notifications');
const _uid = 'e23b32cc-347a-42d9-9c03-12626625a0eb';
const _key = 'synthetic-key';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> pluginCalls;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    AwesomeNotificationsPlatform.operatingSystem = 'ios';
    AwesomeNotificationsPlatform.resetInstance();
    pluginCalls = [];
    messenger.setMockMethodCallHandler(_plugin, (call) async {
      pluginCalls.add(call);
      return switch (call.method) {
        'getLocalTimeZoneIdentifier' || 'getUtcTimeZoneIdentifier' => 'UTC',
        'getInitialAction' => null,
        _ => true,
      };
    });
  });

  tearDown(() {
    for (final channel in [_ui, _run, _plugin]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    debugDefaultTargetPlatformOverride = null;
    AwesomeNotificationsPlatform.resetInstance();
  });

  for (final reservation in <int?>[null, 0, -2, 42]) {
    test('iOS reserves before foreground submission ($reservation)', () async {
      messenger.setMockMethodCallHandler(_ui, (call) async {
        expect(call.method, 'reserve');
        expect(call.arguments, _key);
        return reservation;
      });
      final platform = NativeNotificationPlatform();
      final result = await platform.show(RoutedNotificationContent(
        title: 'Fixture',
        body: 'Fixture <b>literal</b> & text',
        target: NotificationTapPayload(
          roomId: fixture.roomId,
          accountUid: _uid,
          notificationEpoch: 2,
          eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
        ),
        deliveryKey: _key,
      ));

      expect(
          result,
          reservation == -2
              ? NotificationDelivery.failed
              : NotificationDelivery.submitted);
      final submissions =
          pluginCalls.where((call) => call.method == 'createNewNotification');
      if (reservation == 0 || reservation == -2) {
        expect(submissions, isEmpty);
      } else {
        final content = submissions.single.arguments['content'] as Map;
        expect(content['id'], reservation ?? greaterThan(0));
        expect(content['channelKey'], 'basic_channel');
        expect(content['body'], 'Fixture ‹b›literal‹/b› & text');
      }
      expect(pluginCalls.map((call) => call.method),
          isNot(contains('requestNotifications')));
    });
  }

  test('a visible iOS message retires the account-scoped key without posting',
      () async {
    final visible = <String>[];
    messenger.setMockMethodCallHandler(_ui, (call) async {
      expect(call.method, 'rememberVisible');
      visible.add(call.arguments as String);
      return 42;
    });
    final notifications =
        MessageNotifications(platform: NativeNotificationPlatform());
    addTearDown(notifications.dispose);
    notifications.bind(fixture.NotificationApi(),
        accountUid: _uid, notificationEpoch: 2);
    notifications.trackVisibleRoom(Object(), () => fixture.roomId);
    await notifications.handleEvent(fixture.event());

    expect(visible.single, startsWith('$_uid/2/'));
    expect(pluginCalls.map((call) => call.method),
        isNot(contains('createNewNotification')));
  });

  for (final cancelled in [false, true]) {
    test('dedicated entry stops on ${cancelled ? 'revocation' : 'expiry'}',
        () async {
      final methods = <String>[];
      messenger.setMockMethodCallHandler(_run, (call) async {
        methods.add(call.method);
        switch (call.method) {
          case 'remaining':
            return 500;
          case 'start':
            return {'scope': 'fixture', 'since': 0, 'deferUntil': 0};
          case 'readLease':
            if (cancelled) {
              await messenger.handlePlatformMessage(
                _run.name,
                const StandardMethodCodec()
                    .encodeMethodCall(const MethodCall('cancel')),
                (_) {},
              );
            }
            return {
              'uid': _uid,
              'epoch': 2,
              'person': 'unused',
              'access': 'fixture',
              'expiry':
                  cancelled ? DateTime.utc(2099).millisecondsSinceEpoch : 0,
              'enabled': true,
              'rooms': <String, bool>{},
            };
          case 'activity':
            expect(call.arguments, 'skip:lease_unavailable');
            return null;
          case 'finish':
            expect(call.arguments, 'stopped');
            return null;
          default:
            fail('Worker attempted ${call.method} after losing authority');
        }
      });

      await entry.appleMessageAlertWorker();

      expect(
          methods, ['remaining', 'start', 'readLease', 'activity', 'finish']);
      expect(pluginCalls, isEmpty);
    });
  }
}
