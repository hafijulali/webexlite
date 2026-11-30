import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';

void main() {
  test('queued A preference writes retain A store after switching to B', () async {
    final values = <String, Object>{};
    final entered = Completer<void>(), release = Completer<void>();
    var selected = 'A', writes = 0;
    ChatNotificationStore store(String uid) => ChatNotificationStore(
      read: (key) => values['$uid:$key'],
      write: (key, value) async {
        if (++writes == 1) { entered.complete(); await release.future; }
        values['$uid:$key'] = value;
      });
    final preferences = ChatNotificationPreferences(
      read: (_) => null, write: (key, value) async => fail('no global fallback'),
      storeForAccount: (_) => store(selected),
    );
    final first = preferences.setGlobalEnabled('person-A', false);
    await entered.future;
    final second = preferences.setRoomEnabled('person-A', 'room-A', true);
    selected = 'B';
    release.complete();
    await Future.wait([first, second]);
    await preferences.drain;
    expect(values.keys, everyElement(startsWith('A:')));
    expect(preferences.globalEnabled('person-A'), isTrue);
    selected = 'A';
    expect(preferences.globalEnabled('person-A'), isFalse);
    expect(preferences.effectiveEnabled('person-A', 'room-A'), isTrue);
  });
}
