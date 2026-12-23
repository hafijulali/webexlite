import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';

import 'message_notifications_test.dart' as fixture;

final _olderIncomingId =
    fixture.restId('MESSAGE', '44444444-4444-4444-8444-444444444444');
final _ownMessageId =
    fixture.restId('MESSAGE', '55555555-5555-4555-8555-555555555555');
final _laterIncomingId =
    fixture.restId('MESSAGE', '66666666-6666-4666-8666-666666666666');

class _PollingApi extends fixture.NotificationApi {
  final messages = <String, Map<String, dynamic>>{};
  final requestedMessageIds = <String>[];
  int messageFailures = 0;

  @override
  Future<Map<String, dynamic>> getMessage(String id,
      {required String roomId}) async {
    messageRequests++;
    requestedMessageIds.add(id);
    if (messageFailures > 0) {
      messageFailures--;
      throw StateError('temporary REST failure');
    }
    return pendingMessage == null
        ? messages[id]!
        : await pendingMessage!.future;
  }

  Map<String, dynamic> message(String id, DateTime time,
      {bool own = false, String text = 'Incoming from REST'}) {
    final value = <String, dynamic>{
      'id': id,
      'roomId': fixture.roomId,
      'personId': own ? fixture.meId : fixture.otherId,
      'created': time.toUtc().toIso8601String(),
      'text': text,
    };
    messages[id] = value;
    return value;
  }

  void activity(DateTime time, List<Map<String, dynamic>> items) {
    roomList = {
      'items': [
        {'id': fixture.roomId, 'lastActivity': time.toUtc().toIso8601String()}
      ]
    };
    messageList = {'items': items};
  }
}

class _BusyRoomsApi extends fixture.NotificationApi {
  _BusyRoomsApi(this.healthyRoomId);
  final String healthyRoomId;
  final requestedMessageRooms = <String>[];

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    messageLists++;
    requestedMessageRooms.add(roomId);
    if (roomId != healthyRoomId) throw StateError('temporary room failure');
    return messageList;
  }
}

void main() {
  testWidgets('newer own message does not swallow the newest incoming alert',
      (tester) async {
    final api = _PollingApi();
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final now = DateTime.now().toUtc();
    final older = api.message(
        _olderIncomingId, now.add(const Duration(seconds: 1)),
        text: 'Older incoming');
    final incoming = api.message(
        fixture.messageId, now.add(const Duration(seconds: 2)),
        text: 'Newest incoming');
    final ownTime = now.add(const Duration(seconds: 3));
    final own =
        api.message(_ownMessageId, ownTime, own: true, text: 'My later reply');
    // Order is intentionally not chronological: created, not list position,
    // determines the most recent incoming candidate.
    api.activity(ownTime, [incoming, own, older]);
    try {
      notifications.startRestFallback(api);
      await tester.pump();

      expect(platform.shown, hasLength(1),
          reason: 'A later own message must not consume an incoming alert.');
      expect(platform.shown.single.body, 'Someone • Newest incoming');
      expect(platform.shown.single.title, 'Verified space');

      // Reconciliation and a delayed Mercury event must share deduplication.
      await tester.pump(const Duration(seconds: 15));
      await notifications.handleEvent(fixture.event());
      await tester.pump();
      expect(platform.shown, hasLength(1));
      expect(api.messageLists, 1);
    } finally {
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets(
      'unchanged room activity skips message fetch until activity moves',
      (tester) async {
    final api = _PollingApi();
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final firstTime = DateTime.now().toUtc().add(const Duration(seconds: 1));
    final first =
        api.message(fixture.messageId, firstTime, text: 'First incoming');
    api.activity(firstTime, [first]);
    try {
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageLists, 1);
      expect(platform.shown, hasLength(1));

      await tester.pump(const Duration(seconds: 15));
      expect(api.roomLists, 2);
      expect(api.messageLists, 1,
          reason:
              'Stable room lastActivity must suppress message-list fetches.');
      expect(api.messageRequests, 1);

      final laterTime = DateTime.now().toUtc().add(const Duration(seconds: 1));
      final later =
          api.message(_laterIncomingId, laterTime, text: 'Later incoming');
      api.activity(laterTime, [first, later]);
      await tester.pump(const Duration(seconds: 15));
      expect(api.roomLists, 3);
      expect(api.messageLists, 2);
      expect(platform.shown.map((content) => content.body),
          ['Someone • First incoming', 'Someone • Later incoming']);
    } finally {
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets('failed message REST verification retries unchanged activity',
      (tester) async {
    final api = _PollingApi()..messageFailures = 1;
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final time = DateTime.now().toUtc().add(const Duration(seconds: 1));
    api.activity(time, [api.message(fixture.messageId, time)]);
    try {
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageRequests, 1);
      expect(platform.shown, isEmpty);

      await tester.pump(const Duration(seconds: 15));
      expect(api.messageLists, 2,
          reason: 'A failed verification must not advance the room watermark.');
      expect(api.messageRequests, 2);
      expect(platform.shown.single.body, 'Someone • Incoming from REST');

      await tester.pump(const Duration(seconds: 15));
      expect(api.messageLists, 2);
      expect(platform.shown, hasLength(1));
    } finally {
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets('failed platform delivery retries without newer room activity',
      (tester) async {
    final api = _PollingApi();
    final platform = fixture.FakeNotificationPlatform()..failDelivery = true;
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final time = DateTime.now().toUtc().add(const Duration(seconds: 1));
    api.activity(time, [api.message(fixture.messageId, time)]);
    try {
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageRequests, 1);
      expect(platform.shown, isEmpty);

      platform.failDelivery = false;
      await tester.pump(const Duration(seconds: 15));
      expect(api.messageLists, 2);
      expect(platform.shown.single.body, 'Someone • Incoming from REST');

      await tester.pump(const Duration(seconds: 15));
      expect(api.messageLists, 2);
      expect(platform.shown, hasLength(1));
    } finally {
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets('account switch drops a late polled message REST result',
      (tester) async {
    final api = _PollingApi();
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final time = DateTime.now().toUtc().add(const Duration(seconds: 1));
    final oldMessage = api.message(fixture.messageId, time,
        text: 'Old-account content must not appear');
    final pending = Completer<Map<String, dynamic>>();
    api.pendingMessage = pending;
    api.activity(time, [oldMessage]);
    final nextApi = fixture.NotificationApi();
    try {
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageRequests, 1,
          reason:
              'Switch accounts while verification, not room lookup, waits.');

      notifications.endSession();
      notifications.bind(nextApi);
      pending.complete(oldMessage);
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));

      expect(notifications.isBoundTo(nextApi), isTrue);
      expect(platform.shown, isEmpty);
      expect(notifications.pending, isNull);
      expect(api.roomLists, 1,
          reason: 'The old account poll timer was canceled.');
      expect(nextApi.roomLists, 0);
    } finally {
      if (!pending.isCompleted) pending.complete(oldMessage);
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets('failing first eight rooms cannot starve a later active room',
      (tester) async {
    final rooms = List.generate(
        9,
        (index) => fixture.restId('ROOM',
            '99999999-9999-4999-8999-${(index + 1).toString().padLeft(12, '0')}'));
    final api = _BusyRoomsApi(rooms.last);
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final time = DateTime.now().toUtc().add(const Duration(seconds: 1));
    api.roomList = {
      'items': [
        for (final id in rooms)
          {'id': id, 'lastActivity': time.toIso8601String()}
      ]
    };
    api.messageList = {
      'items': [
        {
          'id': fixture.messageId,
          'roomId': rooms.last,
          'personId': fixture.otherId,
          'created': time.toIso8601String(),
        }
      ]
    };
    try {
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageLists, 8,
          reason:
              'Each reconciliation must retain its eight-room REST budget.');
      expect(platform.shown, isEmpty);

      await tester.pump(const Duration(seconds: 15));
      expect(api.requestedMessageRooms, contains(rooms.last),
          reason: 'Retrying failed rooms must not monopolize every poll.');
      expect(api.messageLists, lessThanOrEqualTo(16));
      expect(platform.shown.single.body, 'Someone • Verified plaintext');
    } finally {
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });

  testWidgets('queued alert viewed before submission stays consumed afterwards',
      (tester) async {
    final api = _PollingApi();
    final platform = fixture.FakeNotificationPlatform();
    final notifications = MessageNotifications(platform: platform)..bind(api);
    final time = DateTime.now().toUtc().add(const Duration(seconds: 1));
    api.activity(time, [api.message(fixture.messageId, time)]);
    final gate = Completer<NotificationDelivery>();
    platform.pendingDelivery = gate;
    var viewing = false;
    notifications.trackVisibleRoom(
        Object(), () => viewing ? fixture.roomId : null);
    try {
      // Hold the serialized native queue while REST verifies the incoming item.
      final blocker = notifications.sendTest();
      await tester.pump();
      expect(platform.shown, hasLength(1));
      expect(platform.shown.single.title, 'WebexLite test notification');
      notifications.startRestFallback(api);
      await tester.pump();
      expect(api.messageRequests, 1);

      // It was not visible during verification, but is visible at queue time.
      viewing = true;
      gate.complete(NotificationDelivery.submitted);
      await tester.pump();
      await blocker;
      expect(platform.shown, hasLength(1));

      viewing = false;
      await tester.pump(const Duration(seconds: 15));
      expect(platform.shown, hasLength(1),
          reason: 'Leaving a viewed room must not resurrect its queued alert.');
      expect(api.messageLists, 1,
          reason: 'Intentional visibility suppression consumes the candidate.');
    } finally {
      if (!gate.isCompleted) gate.complete(NotificationDelivery.submitted);
      notifications.endSession();
      notifications.dispose();
      await tester.pump();
    }
  });
}
