import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/services/desktop_message_alerts_native.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_platform_native.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';
import 'package:webexlite/main.dart' as entry;

import 'message_notifications_test.dart' as fixture;

const _ui = MethodChannel('webexlite/desktop_message_alerts');
const _worker = MethodChannel('webexlite/desktop_message_alert_worker');
const _uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _roomUuid = '10000000-0000-0000-0000-000000000001';
const _messageUuid = '30000000-0000-0000-0000-000000000001';
const _key = '$_uid/2/$_roomUuid/$_messageUuid';

String _id(String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$uuid'));
final _room = _id('ROOM', _roomUuid);
final _own = _id('PEOPLE', '20000000-0000-0000-0000-000000000001');
final _other = _id('PEOPLE', '20000000-0000-0000-0000-000000000002');

NotificationTapPayload _tap(int epoch, String event) => NotificationTapPayload(
    roomId: _room, accountUid: _uid, notificationEpoch: epoch, eventId: event);

class _Http implements HttpClientAdapter {
  _Http(this.respond);
  final FutureOr<ResponseBody> Function(RequestOptions, Future<void>?) respond;
  final requests = <RequestOptions>[];
  bool closed = false;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) async {
    requests.add(options);
    return await respond(options, cancelFuture);
  }

  @override
  void close({bool force = false}) => closed = true;
}

ResponseBody _page(List<Map<String, Object>> rows) =>
    ResponseBody.fromString(jsonEncode({'items': rows}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> nativeCall(MethodChannel channel, String method,
          [Object? arguments]) =>
      messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec()
            .encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );

  final since = DateTime.now().subtract(const Duration(minutes: 10));
  final lease = {
    'scope': 'fixture-scope',
    'uid': _uid,
    'epoch': 2,
    'person': _own,
    'access': 'fixture-access',
    'expiry':
        DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
    'enabled': true,
    'rooms': <String, bool>{},
  };
  final start = {
    'since': since.millisecondsSinceEpoch,
    'scope': lease['scope'],
    'cursor': null,
    'deferUntil': 0,
  };
  final account = AccountRecord(
    uid: _uid,
    userId: _own,
    notificationEpoch: 2,
    token: Token(
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresIn: DateTime.utc(2099),
    ),
  );

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.linux);
  tearDown(() {
    messenger.setMockMethodCallHandler(_worker, null);
    messenger.setMockMethodCallHandler(_ui, null);
    _ui.setMethodCallHandler(null);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final scenario in ['portable', 'denied', 'superseded', 'eligible']) {
    test('$scenario desktop publication observes native authority', () async {
      final calls = <MethodCall>[];
      final activating = Completer<void>();
      final scope = Completer<String>();
      messenger.setMockMethodCallHandler(_ui, (call) async {
        calls.add(call);
        return switch (call.method) {
          'pause' || 'disable' || 'publish' => true,
          'capability' => scenario != 'portable',
          'permission' => scenario != 'denied',
          'activate' => (() {
              activating.complete();
              return scope.future;
            })(),
          _ => fail('Unexpected foreground method'),
        };
      });

      publishDesktopMessageAlerts(account, {
        'enabled': false,
        'rooms': {_room: true},
      });
      if (scenario == 'eligible' || scenario == 'superseded') {
        await activating.future;
        if (scenario == 'superseded') {
          publishDesktopMessageAlerts(null, const {});
        }
        scope.complete('generation');
      }
      await Future<void>.delayed(Duration.zero);

      final methods = calls.map((call) => call.method).toList();
      expect(methods.first, 'pause');
      switch (scenario) {
        case 'portable':
          expect(methods, ['pause', 'capability']);
        case 'denied':
          expect(methods, ['pause', 'capability', 'permission']);
        case 'superseded':
          expect(methods,
              ['pause', 'capability', 'permission', 'activate', 'disable']);
        case 'eligible':
          final publish = calls.last;
          expect(publish.method, 'publish');
          expect(publish.arguments, {
            'scope': 'generation',
            'uid': _uid,
            'epoch': 2,
            'person': _own,
            'access': 'fixture-access',
            'expiry': DateTime.utc(2099).millisecondsSinceEpoch,
            'enabled': false,
            'rooms': {_room: true},
          });
      }
    });
  }

  test('desktop tap routing validates cold and warm account epoch', () async {
    final cold = _tap(1, 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');
    final warm = _tap(2, 'cccccccc-cccc-4ccc-8ccc-cccccccccccc');
    messenger.setMockMethodCallHandler(
        _ui,
        (call) async => switch (call.method) {
              'capability' || 'permission' => true,
              'initialTap' => cold.toMap(),
              _ => fail('Unexpected foreground method'),
            });
    final notifications =
        MessageNotifications(platform: NativeNotificationPlatform());
    addTearDown(notifications.dispose);
    await notifications.initialize();
    notifications.bind(fixture.NotificationApi(),
        accountUid: _uid, notificationEpoch: 2);
    expect(notifications.pending, isNull);
    await nativeCall(_ui, 'tap', {...warm.toMap(), 'extra': 'invalid'});
    expect(notifications.pending, isNull);
    await nativeCall(_ui, 'tap', warm.toMap());
    final pending = notifications.pending!;
    expect(pending.roomId, _room);
    notifications.consume(pending);
    await nativeCall(_ui, 'tap', warm.toMap());
    expect(notifications.pending, isNull);
  });

  for (final scenario in [
    'initial',
    'delayed native tap',
    'expired before bind',
    'expired after bind',
    'expired during lookup',
    'different UID',
    'different epoch',
    'superseded by warm',
  ]) {
    test('Linux cold intent observes account readiness: $scenario', () async {
      var now = DateTime.utc(2026, 12, 1);
      final deadline = now.add(const Duration(minutes: 1));
      final cold = _tap(2, 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');
      final warm = NotificationTapPayload(
          roomId: fixture.roomId,
          accountUid: _uid,
          notificationEpoch: 2,
          eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc');
      final envelope = {
        'tap': cold.toMap(),
        'expiresAt': deadline.millisecondsSinceEpoch,
      };
      final delayed = scenario == 'delayed native tap';
      messenger.setMockMethodCallHandler(
          _ui,
          (call) async => switch (call.method) {
                'capability' || 'permission' => true,
                'initialTap' => delayed ? null : envelope,
                _ => fail('Unexpected foreground method'),
              });
      final notifications = MessageNotifications(
          platform: NativeNotificationPlatform(), clock: () => now);
      addTearDown(notifications.dispose);
      await notifications.initialize();
      if (delayed) await nativeCall(_ui, 'tap', envelope);
      expect(notifications.pending, isNull);
      notifications.endSession();
      expect(notifications.pending, isNull);

      if (scenario == 'expired before bind') now = deadline;
      if (scenario == 'superseded by warm') {
        await nativeCall(_ui, 'tap', warm.toMap());
      }
      final api = fixture.NotificationApi();
      notifications.bind(api,
          accountUid: scenario == 'different UID'
              ? 'dddddddd-dddd-4ddd-8ddd-dddddddddddd'
              : _uid,
          notificationEpoch: scenario == 'different epoch' ? 3 : 2);

      if (scenario == 'expired before bind' ||
          scenario == 'different UID' ||
          scenario == 'different epoch') {
        expect(notifications.pending, isNull);
        notifications.bind(api, accountUid: _uid, notificationEpoch: 2);
        expect(notifications.pending, isNull);
        return;
      }

      final intent = notifications.pending!;
      expect(intent.roomId,
          scenario == 'superseded by warm' ? fixture.roomId : _room);
      if (scenario == 'expired after bind') {
        now = deadline;
        expect(notifications.pending, isNull);
        expect(notifications.isCurrent(intent, api), isFalse);
        return;
      }
      notifications.consume(intent);
      if (scenario == 'expired during lookup') {
        final response = Completer<Map<String, dynamic>>();
        api.roomResponse = (_) => response.future;
        final lookup = notifications.resolveRoom(intent, api);
        now = deadline;
        response.complete({
          'id': _room,
          'title': 'Fixture',
          'type': 'group',
        });
        expect(await lookup, isNull);
        return;
      }
      expect((await notifications.resolveRoom(intent, api))?.id, intent.roomId);
      await nativeCall(_ui, 'tap', envelope);
      expect(notifications.pending, isNull);
    });
  }

  test('managed foreground posts through the same native delivery key',
      () async {
    final tap = _tap(2, 'cccccccc-cccc-4ccc-8ccc-cccccccccccc');
    var permission = false;
    var posted = 0;
    messenger.setMockMethodCallHandler(
        _ui,
        (call) async => switch (call.method) {
              'capability' => true,
              'permission' => permission,
              'initialTap' => null,
              'post' => (() {
                  expect(call.arguments, {'key': _key, 'tap': tap.toMap(), 'body': 'Fixture', 'title': 'Fixture'});
                  return ++posted == 1 ? 'posted' : 'handled';
                })(),
              _ => fail('Unexpected foreground method'),
            });
    final platform = NativeNotificationPlatform();
    final content = RoutedNotificationContent(
        title: 'Fixture', body: 'Fixture', target: tap, deliveryKey: _key);
    expect(await platform.show(content), NotificationDelivery.denied);
    expect(posted, 0);
    permission = true;
    expect(await platform.show(content), NotificationDelivery.submitted);
    expect(await platform.show(content), NotificationDelivery.submitted);
    expect(posted, 2);
  });

  final utcCreatedAt =
      DateTime.utc(2026, 12, 1, 8, 30, 5, 123).millisecondsSinceEpoch;
  for (final (label, created, expected, platform) in [
    ('UTC', '2026-12-01T08:30:05.123Z', utcCreatedAt, TargetPlatform.linux),
    (
      'offset',
      '2026-12-01T10:30:05.123+02:00',
      utcCreatedAt,
      TargetPlatform.linux
    ),
    ('absent', null, null, TargetPlatform.linux),
    ('invalid date', '2026-02-30T08:30:05Z', null, TargetPlatform.linux),
    ('no timezone', '2026-12-01T08:30:05', null, TargetPlatform.linux),
    ('non-string', utcCreatedAt, null, TargetPlatform.linux),
    (
      'Windows payload',
      '2026-12-01T08:30:05.123Z',
      null,
      TargetPlatform.windows
    ),
  ]) {
    for (final visibility in ['hidden', 'visible', 'visible while queued']) {
      test('$platform $visibility uses verified message time ($label)',
          () async {
        debugDefaultTargetPlatformOverride = platform;
        final deliveries = <MethodCall>[];
        messenger.setMockMethodCallHandler(_ui, (call) async {
          switch (call.method) {
            case 'capability':
            case 'permission':
              return true;
            case 'initialTap':
              return null;
            case 'post':
            case 'rememberVisible':
              deliveries.add(call);
              return call.method == 'post' ? 'posted' : null;
            default:
              fail('Unexpected foreground method');
          }
        });
        final api = fixture.NotificationApi()
          ..messageOverride = {
            'id': fixture.messageId,
            'roomId': fixture.roomId,
            'personId': fixture.otherId,
            if (created != null) 'created': created,
          };
        final notifications =
            MessageNotifications(platform: NativeNotificationPlatform());
        addTearDown(notifications.dispose);
        notifications.bind(api, accountUid: _uid, notificationEpoch: 2);
        var visibleChecks = 0;
        if (visibility != 'hidden') {
          notifications.trackVisibleRoom(Object(), () {
            if (visibility == 'visible while queued' && visibleChecks++ == 0) {
              return null;
            }
            return fixture.roomId;
          });
        }
        final event = fixture.event();
        (event['data']['activity'] as Map)['created'] = '2026-01-01T00:00:00Z';
        await notifications.handleEvent(event);
        await notifications.handleEvent(event);

        expect(api.messageRequests, 1);
        final delivery = deliveries.single;
        final arguments = Map<String, Object?>.from(delivery.arguments as Map);
        if (visibility == 'hidden') {
          expect(delivery.method, 'post');
          final tap = NotificationTapPayload.parse(
              Map<String, String>.from(arguments.remove('tap') as Map));
          expect(tap?.accountUid, _uid);
          expect(tap?.notificationEpoch, 2);
        } else {
          expect(delivery.method, 'rememberVisible');
        }
        expect(arguments, {
          'key': '$_uid/2/${fixture.roomUuid}/${fixture.messageUuid}',
          if (visibility == 'hidden') ...{
            'body': 'Someone • Message content unavailable',
            'title': 'Verified space',
          },
          if (expected != null) 'createdAt': expected,
        });
      });
    }
  }

  for (final scenario in [
    'complete',
    'expired',
    'foreign',
    'revoked',
    'retry'
  ]) {
    test('desktop shared poller handles $scenario through the native port',
        () async {
      final calls = <MethodCall>[];
      final http = _Http((request, cancellation) async {
        if (scenario == 'revoked') {
          await nativeCall(_worker, 'invalidate');
          await cancellation;
        }
        if (scenario == 'retry') {
          return ResponseBody.fromString('{}', 429, headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
            'retry-after': ['60'],
          });
        }
        if (request.uri.path == '/v1/rooms') {
          return _page([
            {'id': _room, 'title': 'Fixture', 'type': 'group'}
          ]);
        }
        return _page([
          {
            'id': _id('MESSAGE', _messageUuid),
            'roomId': _room,
            'roomType': 'group',
            'personId': _other,
            'created':
                since.add(const Duration(minutes: 1)).toUtc().toIso8601String(),
          }
        ]);
      });
      messenger.setMockMethodCallHandler(_worker, (call) async {
        calls.add(call);
        return switch (call.method) {
          'remaining' => 5000,
          'start' => start,
          'readLease' => {
              ...lease,
              if (scenario == 'expired') 'expiry': 0,
              if (scenario == 'foreign') 'scope': 'another-generation',
            },
          'valid' || 'checkpoint' => true,
          'post' => 'posted',
          'defer' || 'finish' => null,
          _ => fail('Unexpected worker method'),
        };
      });

      await runDesktopMessageAlertWorker(adapter: http);

      expect(calls.singleWhere((call) => call.method == 'readLease').arguments,
          {'scope': lease['scope']});
      final posts = calls.where((call) => call.method == 'post');
      final finalCheckpoints = calls.where((call) =>
          call.method == 'checkpoint' &&
          (call.arguments as Map)['cursor'] == null);
      if (scenario == 'complete') {
        expect(http.requests.map((request) => request.uri.pathSegments.take(2).join('/')),
            ['v1/rooms', 'v1/messages', 'v1/people']);
        expect(http.requests.last.headers['Authorization'],
            'Bearer fixture-access');
        final post = posts.single.arguments as Map;
        expect(post['key'], _key);
        expect(post['title'], 'Fixture');
        expect(post['body'], 'Someone • Message content unavailable');
        expect(
            NotificationTapPayload.parse(
                    Map<String, String>.from(post['tap'] as Map))
                ?.roomId,
            _room);
        expect(finalCheckpoints, hasLength(1));
      } else {
        expect(posts, isEmpty);
        expect(finalCheckpoints, isEmpty);
      }
      if (scenario == 'expired' || scenario == 'foreign') {
        expect(http.requests, isEmpty);
      } else {
        expect(http.closed, isTrue);
      }
      if (scenario == 'retry') {
        final defer = calls.singleWhere((call) => call.method == 'defer');
        expect((defer.arguments as Map)['until'],
            greaterThan(DateTime.now().millisecondsSinceEpoch));
      }
      expect(calls.where((call) => call.method == 'finish').single.arguments, {
        'result': switch (scenario) {
          'complete' => 'completed',
          'retry' => 'retry',
          _ => 'stopped',
        },
      });
    });
  }

  test('Windows named worker entry leaves the app bootstrap untouched',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_worker, (call) async {
      calls.add(call);
      return call.method == 'remaining' ? 0 : null;
    });
    await entry.desktopMessageAlertWorker();
    expect(calls.map((call) => call.method), ['remaining', 'finish']);
    expect(calls.last.arguments, {'result': 'stopped'});
  });

  for (final scenario in ['missing', 'deadline exhausted', 'ineligible']) {
    testWidgets('Linux worker argv stops headlessly with bridge $scenario',
        (tester) async {
      const root = Key('untouched root');
      await tester.pumpWidget(const SizedBox.shrink(key: root));
      tester.binding.platformDispatcher.defaultRouteNameTestValue =
          entry.readOnlyStartupRecoveryRoute;
      addTearDown(
          tester.binding.platformDispatcher.clearDefaultRouteNameTestValue);
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(_worker, (call) async {
        calls.add(call);
        if (scenario == 'missing') throw MissingPluginException();
        if (call.method == 'remaining') {
          return scenario == 'ineligible' ? 5000 : 0;
        }
        return null;
      });

      try {
        await entry.main(['--message-alert-worker']);
        await tester.pump();

        expect(find.byKey(root), findsOneWidget);
        expect(find.byType(entry.ReadOnlyStartupRecoveryApp), findsNothing);
        expect(
            calls.map((call) => call.method),
            switch (scenario) {
              'ineligible' => ['remaining', 'start', 'activity', 'finish'],
              _ => ['remaining', 'finish'],
            });
        expect(calls.last.arguments, {'result': 'stopped'});
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  for (final (target, arguments) in [
    (TargetPlatform.linux, <String>[]),
    (TargetPlatform.linux, ['--message-alert-worker', '--extra']),
    (TargetPlatform.linux, ['--message-alert-worker=1']),
    (TargetPlatform.android, ['--message-alert-worker']),
    (TargetPlatform.iOS, ['--message-alert-worker']),
    (TargetPlatform.windows, ['--message-alert-worker']),
  ]) {
    testWidgets('$target argv $arguments keeps the existing startup route',
        (tester) async {
      debugDefaultTargetPlatformOverride = target;
      tester.binding.platformDispatcher.defaultRouteNameTestValue =
          entry.readOnlyStartupRecoveryRoute;
      addTearDown(
          tester.binding.platformDispatcher.clearDefaultRouteNameTestValue);
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(_worker, (call) async {
        calls.add(call);
        return null;
      });

      try {
        await entry.main(arguments);
        await tester.pump();

        expect(find.byType(entry.ReadOnlyStartupRecoveryApp), findsOneWidget);
        expect(calls, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
