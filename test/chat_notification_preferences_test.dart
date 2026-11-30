import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';

void main() {
  late Map<String, Object> storage;
  late ChatNotificationPreferences preferences;
  ChatNotificationPreferences load() => ChatNotificationPreferences(
      read: (key) => storage[key],
      write: (key, value) async => storage[key] = value);

  setUp(() {
    storage = {};
    preferences = load();
  });
  tearDown(() => preferences.dispose());

  test('new accounts inherit enabled and room override is absent', () {
    expect(preferences.globalEnabled('account-a'), isTrue);
    expect(preferences.effectiveEnabled('account-a', 'room'), isTrue);
    expect(preferences.roomOverride('account-a', 'room'), isNull);
  });

  test('explicit enabled room overrides a disabled account default', () async {
    await preferences.setGlobalEnabled('account-a', false);
    await preferences.setRoomEnabled('account-a', 'room', true);
    expect(preferences.globalEnabled('account-a'), isFalse);
    expect(preferences.effectiveEnabled('account-a', 'room'), isTrue);
    expect(preferences.effectiveEnabled('account-a', 'other-room'), isFalse);
  });

  test('disabled override survives global changes and can return to inherit',
      () async {
    await preferences.setRoomEnabled('account-a', 'room', false);
    await preferences.setGlobalEnabled('account-a', false);
    await preferences.setGlobalEnabled('account-a', true);
    expect(preferences.effectiveEnabled('account-a', 'room'), isFalse);
    await preferences.setRoomEnabled('account-a', 'room', null);
    expect(preferences.roomOverride('account-a', 'room'), isNull);
    expect(preferences.effectiveEnabled('account-a', 'room'), isTrue);
  });

  test('persisted preferences are account scoped and reloadable', () async {
    await preferences.setGlobalEnabled('account-a', false);
    await preferences.setRoomEnabled('account-a', 'room', true);
    await preferences.setRoomEnabled('account-b', 'room', false);
    final reloaded = load();
    expect(reloaded.globalEnabled('account-a'), isFalse);
    expect(reloaded.effectiveEnabled('account-a', 'room'), isTrue);
    expect(reloaded.globalEnabled('account-b'), isTrue);
    expect(reloaded.effectiveEnabled('account-b', 'room'), isFalse);
    expect(reloaded.effectiveEnabled('account-c', 'room'), isTrue);
    reloaded.dispose();
  });

  test('concurrent setters serialize snapshots without losing account changes',
      () async {
    final firstWrite = Completer<void>();
    var writes = 0;
    preferences.dispose();
    preferences = ChatNotificationPreferences(
        read: (key) => storage[key],
        write: (key, value) async {
          if (++writes == 1) await firstWrite.future;
          storage[key] = value;
        });
    final global = preferences.setGlobalEnabled('account-a', false);
    final room = preferences.setRoomEnabled('account-b', 'room', false);
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    firstWrite.complete();
    await Future.wait([global, room]);
    expect(preferences.globalEnabled('account-a'), isFalse);
    expect(preferences.effectiveEnabled('account-b', 'room'), isFalse);
    expect(writes, 2);
  });

  test('failed persistence does not claim change and later writes still work',
      () async {
    var fail = true;
    preferences.dispose();
    preferences = ChatNotificationPreferences(
        read: (key) => storage[key],
        write: (key, value) async {
          if (fail) throw StateError('storage unavailable');
          storage[key] = value;
        });
    await expectLater(
        preferences.setGlobalEnabled('account-a', false), throwsStateError);
    expect(preferences.globalEnabled('account-a'), isTrue);
    fail = false;
    await preferences.setRoomEnabled('account-a', 'room', false);
    expect(preferences.effectiveEnabled('account-a', 'room'), isFalse);
  });

  test('malformed stored preferences fail back to enabled without coercion',
      () {
    storage['chat_notification_preferences_v1'] = {
      'account-a': {
        'enabled': 'false',
        'rooms': {'room': 'true'}
      },
      'account-b': false,
    };
    expect(preferences.globalEnabled('account-a'), isTrue);
    expect(preferences.roomOverride('account-a', 'room'), isNull);
    expect(preferences.globalEnabled('account-b'), isTrue);
  });

  test('getters reflect restored storage and notify only after accepted writes',
      () async {
    var changes = 0;
    preferences.addListener(() => changes++);
    await preferences.setGlobalEnabled('account-a', false);
    expect(changes, 1);
    storage.clear();
    expect(preferences.globalEnabled('account-a'), isTrue);
  });
}
