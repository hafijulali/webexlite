import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/mercury_events.dart';

void main() {
  final roomId = base64Encode(utf8.encode('ciscospark://us/ROOM/room-123'));
  Map<String, dynamic> activity(String target) => {
        'data': {
          'eventType': 'conversation.activity',
          'activity': {
            'verb': 'post',
            'target': {'id': target},
            'object': {'content': 'encrypted-content-not-to-be-displayed'},
          },
        },
      };

  test('matches Mercury conversation UUID to REST room ID', () {
    expect(mercuryEventAffectsRoom(activity('room-123'), roomId), isTrue);
  });
  test('does not refresh a different room', () {
    expect(mercuryEventAffectsRoom(activity('other-room'), roomId), isFalse);
  });
  test('ignores protocol frames and malformed event data', () {
    for (final event in <Map<String, dynamic>>[
      {},
      {'data': 'bad'},
      {'type': 'pong'},
    ]) {
      expect(mercuryEventAffectsRoom(event, roomId), isFalse);
    }
  });
  test('readiness invalidates REST data to recover messages missed offline',
      () {
    for (final eventType in [
      'mercury.buffer_state',
      'mercury.registration_status'
    ]) {
      expect(
          mercuryEventAffectsRoom({
            'data': {'eventType': eventType}
          }, roomId),
          isTrue);
    }
  });
  test('invalid REST IDs are safe and exact target IDs also match', () {
    expect(mercuryEventAffectsRoom(activity('room-123'), '%%%'), isFalse);
    expect(mercuryEventAffectsRoom(activity(roomId), roomId), isTrue);
  });
  test('message invalidation uses activity ID and the verified room cluster',
      () {
    const uuid = '12345678-1234-1234-1234-123456789abc';
    final frame = activity('room-123');
    final data = frame['data'] as Map;
    final event = data['activity'] as Map;
    event['id'] = uuid;
    final expected = base64Encode(utf8.encode('ciscospark://us/MESSAGE/$uuid'));
    expect(mercuryMessageIdForRoom(frame, roomId), expected);
    event['id'] = expected;
    event['verb'] = 'update';
    expect(mercuryMessageIdForRoom(frame, roomId), expected);
    event['id'] = base64Encode(utf8.encode('ciscospark://eu/MESSAGE/$uuid'));
    expect(mercuryMessageIdForRoom(frame, roomId), isNull);
    event['id'] = uuid;
    event['verb'] = 'delete';
    expect(mercuryMessageIdForRoom(frame, roomId), isNull);
    event['verb'] = 'post';
    event['id'] = 'not-a-resource';
    expect(mercuryMessageIdForRoom(frame, roomId), isNull);
    event.remove('id');
    expect(mercuryMessageIdForRoom(frame, roomId), isNull,
        reason: 'Encrypted object content is not a message ID');
  });
}
