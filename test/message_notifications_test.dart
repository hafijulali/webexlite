import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:awesome_notifications/awesome_notifications_platform_interface.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/notification_platform_native.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_tap_payload.dart';

String restId(String type, String value) =>
    base64.encode(utf8.encode('ciscospark://eu/$type/$value'));
const roomUuid = '11111111-1111-4111-8111-111111111111';
const messageUuid = '22222222-2222-4222-8222-222222222222';
final roomId = restId('ROOM', roomUuid);
final messageId = restId('MESSAGE', messageUuid);
final meId = base64.encode(
    utf8.encode('ciscospark://us/PEOPLE/33333333-3333-4333-8333-333333333333'));
final otherId = base64.encode(
    utf8.encode('ciscospark://us/PEOPLE/77777777-7777-4777-8777-777777777777'));

class NotificationApi implements WebexApis, WebexNotificationLabelReader {
  String? senderName;
  final senderRequests = <String>[];

  @override
  Future<String?> notificationSender(String id,
      {CancelToken? cancelToken}) async {
    senderRequests.add(id);
    return senderName;
  }

  @override
  Future<String?> notificationRoom(String id,
          {CancelToken? cancelToken}) async =>
      null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  String sender = otherId;
  int messageRequests = 0;
  Completer<Map<String, dynamic>>? pendingMessage;
  bool inaccessible = false;
  Map<String, dynamic>? messageOverride;
  Map<String, dynamic> roomList = {'items': <dynamic>[]};
  Map<String, dynamic> messageList = {'items': <dynamic>[]};
  Completer<Map<String, dynamic>>? pendingRooms;
  int roomLists = 0;
  int messageLists = 0;
  final requestedRooms = <String>[];
  Future<Map<String, dynamic>> Function(String)? roomResponse;
  @override
  Future<Map<String, dynamic>> getMe() async => {'id': meId};
  @override
  Future<Map<String, dynamic>> getRoom(String id) async {
    requestedRooms.add(id);
    if (roomResponse != null) return roomResponse!(id);
    if (inaccessible) throw StateError('not a member');
    return {
      'id': id,
      'title': 'Verified space',
      'type': 'group',
      'creatorId': meId,
      'created': '2026-11-29T00:00:00Z'
    };
  }

  @override
  Future<Map<String, dynamic>> getMessage(String id,
      {required String roomId}) async {
    messageRequests++;
    return pendingMessage?.future ??
        Future.value(messageOverride ??
            {
              'id': id,
              'roomId': roomId,
              'personId': sender,
              'text': 'Verified plaintext'
            });
  }

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    messageLists++;
    return messageList;
  }

  @override
  Future<Map<String, dynamic>> getRooms(
      {int max = 10,
      String sortBy = 'lastactivity',
      String? search,
      String? teamId,
      String? type}) async {
    roomLists++;
    return pendingRooms == null ? roomList : await pendingRooms!.future;
  }

  @override
  Future<Map<String, dynamic>> getCalls(
          {int max = 10,
          String? callType,
          String? before,
          String? after}) async =>
      {'items': <dynamic>[]};
}

class FakeNotificationPlatform implements NotificationPlatform {
  NotificationPermission permission = NotificationPermission.granted;
  int permissionRequests = 0;
  int cleared = 0;
  bool foreground = true;
  bool failDelivery = false;
  Completer<NotificationDelivery>? pendingDelivery;
  final shown = <NotificationContent>[];
  @override
  bool get isForeground => foreground;
  @override
  Future<void> initialize() async {}
  @override
  Future<NotificationPermission> requestPermission() async {
    permissionRequests++;
    return permission;
  }

  @override
  Future<NotificationPermission> getPermission() async => permission;
  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    if (failDelivery) throw StateError('platform failed');
    shown.add(content);
    return pendingDelivery?.future ??
        Future.value(NotificationDelivery.submitted);
  }

  @override
  Future<void> clear() async {
    cleared++;
  }
}

Map<String, dynamic> event({String verb = 'post', String? id}) => {
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'id': id ?? messageUuid,
          'verb': verb,
          'target': {'id': roomUuid, 'globalId': roomId},
          'object': {
            'id': 'WRONG-OBJECT-ID',
            'content': 'ENCRYPTED DO NOT SHOW'
          }
        }
      }
    };

class DelayedUpdateSession extends WebexServiceSession {
  DelayedUpdateSession(this.api) : super(createApi: (_) => api);
  final WebexApis api;
  final response = Completer<WebexApis?>();
  @override
  WebexApis? get current => api;
  @override
  Future<WebexApis?> update(Token? token) => response.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NotificationApi api;
  late FakeNotificationPlatform platform;
  late MessageNotifications notifications;
  late DateTime sessionTime;
  setUp(() {
    sessionTime = DateTime.now().toUtc();
    api = NotificationApi();
    platform = FakeNotificationPlatform();
    notifications = MessageNotifications(platform: platform)..bind(api);
  });
  tearDown(() {
    notifications.endSession();
    notifications.dispose();
  });
  test('blocked rooms skip delivery and reject a previously posted click',
      () async {
    var blocked = true;
    final service = MessageNotifications(
      platform: platform,
      isRoomBlocked: (id) => blocked && id == roomId,
    )..bind(api);
    addTearDown(service.dispose);

    await service.handleEvent(event());
    expect(api.messageRequests, 0);
    expect(platform.shown, isEmpty);

    blocked = false;
    await service.handleEvent(event());
    expect(platform.shown, hasLength(1));
    platform.shown.single.onClick?.call();
    final intent = service.pending!;

    blocked = true;
    expect(service.pending, isNull);
    expect(await service.resolveRoom(intent, api), isNull);
    service.consume(intent);
    platform.shown.single.onClick?.call();
    blocked = false;
    expect(service.pending, isNull);
  });

  test('a block during message lookup prevents foreground delivery', () async {
    var blocked = false;
    final service = MessageNotifications(
      platform: platform,
      isRoomBlocked: (id) => blocked && id == roomId,
    )..bind(api);
    addTearDown(service.dispose);
    final request = Completer<Map<String, dynamic>>();
    api.pendingMessage = request;
    final delivery = service.handleEvent(event());
    await Future<void>.delayed(Duration.zero);
    expect(api.messageRequests, 1);

    blocked = true;
    request.complete({
      'id': messageId,
      'roomId': roomId,
      'personId': otherId,
      'text': 'Synthetic message',
    });
    await delivery;
    expect(platform.shown, isEmpty);
  });

  test('startup never requests permission', () async {
    await notifications.initialize();
    expect(platform.permissionRequests, 0);
  });
  void preparePolledMessage({DateTime? created}) {
    final time = created ?? sessionTime.add(const Duration(seconds: 1));
    api.roomList = {
      'items': [
        {'id': roomId, 'lastActivity': time.toIso8601String()}
      ]
    };
    api.messageList = {
      'items': [
        {
          'id': messageId,
          'roomId': roomId,
          'personId': otherId,
          'created': time.toIso8601String()
        }
      ]
    };
  }

  void bindPollingFixture() {
    notifications.endSession();
    notifications.dispose();
    sessionTime = DateTime.now().toUtc();
    api = NotificationApi();
    platform = FakeNotificationPlatform();
    notifications = MessageNotifications(platform: platform)..bind(api);
  }

  testWidgets(
      'REST fallback notifies without a Mercury event and deduplicates both paths',
      (tester) async {
    bindPollingFixture();
    api.senderName = '  Mina  ';
    preparePolledMessage();
    notifications.startRestFallback(api);
    await tester.pump();
    expect(platform.shown.single.title, 'Verified space');
    expect(api.senderRequests, [otherId]);
    expect(platform.shown.single.body, 'Mina • Verified plaintext');
    await notifications.handleEvent(event());
    await tester.pump(const Duration(seconds: 15));
    expect(platform.shown, hasLength(1));
    expect(api.messageLists, 1,
        reason: 'Unchanged rooms must not be re-fetched.');
    notifications.endSession();
  });

  testWidgets('REST fallback ignores history from before this login session',
      (tester) async {
    bindPollingFixture();
    preparePolledMessage(
        created: sessionTime.subtract(const Duration(hours: 1)));
    notifications.startRestFallback(api);
    await tester.pump();
    expect(platform.shown, isEmpty);
    expect(api.messageLists, 0);
    notifications.endSession();
  });

  testWidgets('REST fallback coalesces starts and never overlaps requests',
      (tester) async {
    bindPollingFixture();
    preparePolledMessage();
    api.pendingRooms = Completer();
    notifications.startRestFallback(api);
    notifications.startRestFallback(api);
    await tester.pump();
    expect(api.roomLists, 1);
    // A slow request must not accumulate polls behind it.
    await tester.pump(const Duration(seconds: 3));
    expect(api.roomLists, 1);
    api.pendingRooms!.complete(api.roomList);
    await tester.pump();
    expect(platform.shown, hasLength(1));
    notifications.endSession();
  });

  testWidgets('logout cancels polling and drops pending old-account results',
      (tester) async {
    bindPollingFixture();
    preparePolledMessage();
    api.pendingRooms = Completer();
    notifications.startRestFallback(api);
    await tester.pump();
    notifications.endSession();
    notifications.bind(NotificationApi());
    api.pendingRooms!.complete(api.roomList);
    await tester.pump(const Duration(seconds: 30));
    expect(platform.shown, isEmpty);
    expect(api.roomLists, 1);
    expect(api.messageLists, 0);
    notifications.endSession();
  });

  testWidgets('REST fallback never polls without notification permission',
      (tester) async {
    bindPollingFixture();
    platform.permission = NotificationPermission.denied;
    notifications.startRestFallback(api);
    await tester.pump();
    expect(api.roomLists, 0);
    expect(platform.shown, isEmpty);
    notifications.endSession();
  });
  test(
      'authoritative incoming message uses activity id and verified EU cluster',
      () async {
    await notifications.handleEvent(event());
    expect(platform.shown.single.body, 'Someone • Verified plaintext');
    expect(platform.shown.single.title, 'Verified space');
    expect(api.requestedRooms, [roomId]);
    expect(platform.shown.single.body, isNot(contains('ENCRYPTED')));
  });
  test('share attachment gets safe fallback without raw encrypted content',
      () async {
    api.messageOverride = {
      'id': messageId,
      'roomId': roomId,
      'personId': otherId,
      'files': ['https://example.com/file']
    };
    await notifications.handleEvent(event(verb: 'share'));
    expect(platform.shown.single.body, 'Someone • New attachment');
  });
  for (final (fields, body) in [
    (
      {'markdown': '**Release** [notes](https://example.invalid/private)'},
      'Release notes'
    ),
    (
      {
        'html':
            '<div>Plan &amp; review</div><script>ignore()</script><p>Next</p>'
      },
      'Plan & review Next'
    ),
    (
      {
        'attachments': [
          {'contentType': 'application/vnd.microsoft.card.adaptive'}
        ]
      },
      'New card'
    ),
    ({'isVoiceClip': true}, 'New voice message'),
    (
      {'text': '  ', 'html': '<style>ignore</style>'},
      'Message content unavailable'
    ),
    ({'text': '${'x' * 238}👨‍👩‍👧!'}, '${'x' * 238}…'),
  ]) {
    test('verified message produces preview: $body', () async {
      api.messageOverride = {
        'id': messageId,
        'roomId': roomId,
        'personId': otherId,
        ...fields,
      };
      await notifications.handleEvent(event());
      expect(platform.shown.single.body, 'Someone • $body');
    });
  }
  test('self messages never notify', () async {
    api.sender = meId;
    await notifications.handleEvent(event());
    expect(platform.shown, isEmpty);
  });
  test('inflight and completed duplicate invalidations notify at most once',
      () async {
    api.pendingMessage = Completer();
    final first = notifications.handleEvent(event());
    await Future<void>.delayed(Duration.zero);
    await notifications.handleEvent(event());
    api.pendingMessage!.complete({
      'id': messageId,
      'roomId': roomId,
      'personId': otherId,
      'text': 'One'
    });
    await first;
    await notifications.handleEvent(event());
    expect(platform.shown, hasLength(1));
    expect(api.messageRequests, 1);
  });
  test('visible active room suppresses but hidden tab does not', () async {
    notifications.trackVisibleRoom(Object(), () => roomId);
    await notifications.handleEvent(event());
    expect(platform.shown, isEmpty);
    platform.foreground = false;
    await notifications
        .handleEvent(event(id: '44444444-4444-4444-8444-444444444444'));
    expect(platform.shown, hasLength(1));
  });
  test('non-post and malformed invalidations do not request message details',
      () async {
    await notifications.handleEvent(event(verb: 'delete'));
    await notifications.handleEvent(event(id: '../../secret'));
    expect(api.messageRequests, 0);
    expect(platform.shown, isEmpty);
  });
  test('mismatched REST message never notifies', () async {
    api.messageOverride = {
      'id': messageId,
      'roomId': 'wrong-room',
      'personId': 'other',
      'text': 'Wrong'
    };
    await notifications.handleEvent(event());
    expect(platform.shown, isEmpty);
  });
  test('raw UUID without proven canonical REST room fails closed', () async {
    final frame = event();
    ((frame['data'] as Map)['activity']['target'] as Map).remove('globalId');
    await notifications.handleEvent(frame);
    expect(platform.shown, isEmpty);
    expect(api.requestedRooms, [roomUuid]);
  });
  test('raw UUID uses canonical REST room cluster, never identity region',
      () async {
    final frame = event();
    ((frame['data'] as Map)['activity']['target'] as Map).remove('globalId');
    api.roomResponse = (_) async =>
        {'id': roomId, 'title': 'EU authoritative', 'type': 'group'};
    await notifications.handleEvent(frame);
    expect(platform.shown.single.title, 'EU authoritative');
  });
  test(
      'canonical colon-qualified conversation cluster is preserved for message id',
      () async {
    final canonical = base64.encode(
        utf8.encode('ciscospark://urn:TEAM:eu-central-1_r/ROOM/$roomUuid'));
    final frame = event();
    ((frame['data'] as Map)['activity']['target'] as Map)['globalId'] =
        canonical;
    await notifications.handleEvent(frame);
    expect(api.requestedRooms, [canonical]);
    expect(platform.shown, hasLength(1));
  });
  test(
      'logout invalidates async results and previously displayed click closures',
      () async {
    await notifications.handleEvent(event());
    final oldClick = platform.shown.single.onClick!;
    notifications.endSession();
    notifications.bind(NotificationApi());
    oldClick();
    expect(notifications.pending, isNull);
    api.pendingMessage = Completer();
    notifications.bind(api);
    final work = notifications.handleEvent(event());
    await Future<void>.delayed(Duration.zero);
    notifications.endSession();
    api.pendingMessage!
        .complete({'id': messageId, 'roomId': roomId, 'personId': 'other'});
    await work;
    expect(platform.shown, hasLength(1));
  });
  test('click queues until shell consumes; token refresh retains session',
      () async {
    await notifications.handleEvent(event());
    notifications.bind(api);
    platform.shown.single.onClick!();
    expect(notifications.pending!.roomId, roomId);
    final intent = notifications.pending!;
    notifications.consume(intent);
    expect(notifications.pending, isNull);
  });
  for (final permission in [
    NotificationPermission.denied,
    NotificationPermission.unsupported,
    NotificationPermission.notRequested
  ]) {
    test('$permission feedback is explicit and never claims delivered',
        () async {
      platform.permission = permission;
      expect(await notifications.enable(), permission);
      expect(await notifications.sendTest(),
          isNot(NotificationDelivery.submitted));
      await notifications.handleEvent(event());
      expect(platform.shown, isEmpty);
    });
  }
  test('REST and platform failures stay contained', () async {
    api.inaccessible = true;
    await notifications.handleEvent(event());
    expect(platform.shown, isEmpty);
    platform.failDelivery = true;
    expect(await notifications.sendTest(), NotificationDelivery.failed);
  });
  test(
      'stored token activation completing after logout cannot rebind notifications',
      () async {
    useLegacyDatabases = true;
    addTearDown(() => useLegacyDatabases = false);
    final session = DelayedUpdateSession(api);
    final work = app.applyStoredToken(
        Token(
                accessToken: 'old',
                refreshToken: '',
                expiresIn: DateTime.now().add(const Duration(hours: 1)))
            .toJson(),
        services: session);
    await Future<void>.delayed(Duration.zero);
    await app.clearCurrentAccountIdentity();
    session.response.complete(api);
    await work;
    expect(app.messageNotifications.isBoundTo(api), isFalse);
    app.messageNotifications.endSession();
    app.token = null;
    app.accessToken = null;
  });
  test(
      'logout closes displayed notifications immediately even while delivery is pending',
      () async {
    platform.pendingDelivery = Completer();
    final work = notifications.handleEvent(event());
    await Future<void>.delayed(Duration.zero);
    expect(platform.shown, hasLength(1));
    notifications.endSession();
    expect(platform.cleared, greaterThan(0));
    platform.pendingDelivery!.complete(NotificationDelivery.submitted);
    await work;
  });
  group('native adapter', () {
    final calls = <MethodCall>[];
    bool initialized = true;
    bool created = true;
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      AwesomeNotificationsPlatform.operatingSystem = 'android';
      AwesomeNotificationsPlatform.resetInstance();
      initialized = true;
      created = true;
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('awesome_notifications'), (call) async {
        calls.add(call);
        if (call.method == 'initialize') return initialized;
        if (call.method == 'getLocalTimeZoneIdentifier' ||
            call.method == 'getUtcTimeZoneIdentifier') {
          return 'UTC';
        }
        if (call.method == 'createNewNotification') return created;
        if (call.method == 'getInitialAction') return null;
        return true;
      });
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      AwesomeNotificationsPlatform.resetInstance();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('awesome_notifications'), null);
    });
    test(
        'registers top-level action callback without requesting startup permission',
        () async {
      final adapter = NativeNotificationPlatform();
      await adapter.initialize();
      final handles =
          calls.firstWhere((call) => call.method == 'setEventHandles');
      expect((handles.arguments as Map).values.whereType<int>(), isNotEmpty);
      expect(calls.where((call) => call.method == 'requestNotifications'),
          isEmpty);
    });
    test('false initialize is unsupported, not a fake working platform',
        () async {
      initialized = false;
      final adapter = NativeNotificationPlatform();
      await adapter.initialize();
      expect(await adapter.getPermission(), NotificationPermission.unsupported);
    });
    test('false native create never reports submitted', () async {
      created = false;
      final adapter = NativeNotificationPlatform();
      await adapter.initialize();
      expect(
          await adapter
              .show(const NotificationContent(title: 'Test', body: 'Test')),
          NotificationDelivery.failed);
    });
    test('Android reserves before native creation and honors a shared reservation',
        () async {
      const bridge = MethodChannel('webexlite/message_alert_work');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var reservations = 0;
      messenger.setMockMethodCallHandler(bridge, (call) async {
        if (call.method == 'initialTap') return null;
        expect(call.method, 'reserve');
        expect(call.arguments, 'synthetic-delivery-key');
        expect(calls.where((call) => call.method == 'createNewNotification'),
            hasLength(reservations));
        return reservations++ == 0 ? 123 : 0;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
      final adapter = NativeNotificationPlatform();
      final target = NotificationTapPayload(
        roomId: roomId, accountUid: roomUuid, notificationEpoch: 1,
        eventId: messageUuid,
      );
      final content = RoutedNotificationContent(
        title: 'Test', body: 'Test', target: target,
        deliveryKey: 'synthetic-delivery-key',
      );
      expect(await adapter.show(content), NotificationDelivery.submitted);
      expect(await adapter.show(content), NotificationDelivery.submitted);
      final args = calls.singleWhere((call) => call.method == 'createNewNotification')
          .arguments as Map;
      expect((args['content'] as Map)['id'], 123);
      expect((args['content'] as Map)['payload'], target.toMap());
    });
    test('Android uses an explicit small icon instead of stripped ic_launcher',
        () async {
      final adapter = NativeNotificationPlatform();
      await adapter.initialize();
      expect(
          (calls.firstWhere((call) => call.method == 'initialize').arguments
              as Map)['defaultIcon'],
          'resource://drawable/res_notification_icon');
      await adapter
          .show(const NotificationContent(title: 'Test', body: 'Test'));
      final creation = calls
          .firstWhere((call) => call.method == 'createNewNotification')
          .arguments as Map;
      expect((creation['content'] as Map)['icon'],
          'resource://drawable/res_notification_icon');
    });
  });
}
