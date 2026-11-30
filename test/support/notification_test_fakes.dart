import 'dart:async';
import 'dart:convert';

import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/notification_platform.dart';

const roomUuid = '11111111-1111-4111-8111-111111111111';
String _id(String kind, String uuid) =>
    base64.encode(utf8.encode('ciscospark://us/$kind/$uuid'));
final roomId = _id('ROOM', roomUuid);
final messageId = _id('MESSAGE', '22222222-2222-4222-8222-222222222222');
final meId = _id('PEOPLE', '33333333-3333-4333-8333-333333333333');
final otherId = _id('PEOPLE', '77777777-7777-4777-8777-777777777777');

class NotificationApi implements WebexApis {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
  Completer<Map<String, dynamic>>? pendingMessage;
  int identityRequests = 0;
  int messageRequests = 0;
  int roomLists = 0;
  Map<String, dynamic> roomList = {'items': <dynamic>[]};
  Map<String, dynamic> messageList = {'items': <dynamic>[]};

  @override
  Future<Map<String, dynamic>> getMe() async {
    identityRequests++;
    return {'id': meId};
  }

  @override
  Future<Map<String, dynamic>> getRoom(String id) async =>
      {'id': roomId, 'title': 'Verified room', 'type': 'group'};
  @override
  Future<Map<String, dynamic>> getMessage(String id,
      {required String roomId}) async {
    messageRequests++;
    return pendingMessage?.future ??
        Future.value({
          'id': id,
          'roomId': roomId,
          'personId': otherId,
          'text': 'Verified plaintext'
        });
  }

  @override
  Future<Map<String, dynamic>> getRooms(
      {int max = 10,
      String sortBy = 'lastactivity',
      String? search,
      String? teamId,
      String? type}) async {
    roomLists++;
    return roomList;
  }

  @override
  Future<Map<String, dynamic>> getMessages(
          {int max = 10,
          String roomId = '',
          String? before,
          String? after}) async =>
      messageList;
}

class FakeNotificationPlatform implements NotificationPlatform {
  Completer<NotificationDelivery>? pendingDelivery;
  final shown = <NotificationContent>[];
  @override
  bool get isForeground => true;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> clear() async {}
  @override
  Future<NotificationPermission> getPermission() async =>
      NotificationPermission.granted;
  @override
  Future<NotificationPermission> requestPermission() => getPermission();
  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    shown.add(content);
    return pendingDelivery?.future ??
        Future.value(NotificationDelivery.submitted);
  }
}

Map<String, dynamic> event() => {
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'verb': 'post',
          'id': messageId,
          'target': {'id': roomId}
        }
      }
    };
