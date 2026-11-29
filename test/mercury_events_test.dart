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
}
