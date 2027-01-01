import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/saved_messages.dart';

class _MemoryStore {
  final values = <String, Object>{};
  Object? read(String key) => values[key];
  Future<void> write(String key, Object value) async => values[key] = value;
}

void main() {
  group('SavedMessages', () {
    late _MemoryStore storage;
    late DateTime now;
    late SavedMessages messages;

    setUp(() {
      storage = _MemoryStore();
      now = DateTime.utc(2027, 1, 1, 10);
      messages = SavedMessages(
        accountId: 'account-a',
        store: SavedMessagesStorePort(read: storage.read, write: storage.write),
        clock: () => now,
      );
    });

    test('saves stable message references without copying message content',
        () async {
      await messages.saveMessage('room-1', 'message-1');
      await messages.saveMessage('room-1', 'message-1');

      expect(messages.savedMessages, hasLength(1));
      expect(messages.savedMessages.single.roomId, 'room-1');
      expect(messages.savedMessages.single.messageId, 'message-1');
      expect(storage.values[SavedMessages.storageKey].toString(),
          isNot(contains('body')));
    });

    test('keeps records isolated by account ID', () async {
      await messages.saveMessage('room-1', 'message-1');
      final otherAccount = SavedMessages(
        accountId: 'account-b',
        store: SavedMessagesStorePort(read: storage.read, write: storage.write),
        clock: () => now,
      );

      expect(otherAccount.savedMessages, isEmpty);
    });

    test('lists reminders by due time and excludes completed reminders',
        () async {
      final later = await messages.setReminder(
          roomId: 'room-1',
          messageId: 'message-1',
          dueAt: now.add(const Duration(hours: 2)));
      final due = await messages.setReminder(
          roomId: 'room-1', messageId: 'message-2', dueAt: now);
      await messages.setReminder(
          roomId: 'room-1',
          messageId: 'message-3',
          dueAt: now.subtract(const Duration(minutes: 1)));

      expect(messages.dueReminders(), hasLength(2));
      expect(messages.reminders.first.id, isNot(later));
      await messages.completeReminder(due);
      expect(messages.dueReminders(), hasLength(1));
      expect(
          messages.reminders.singleWhere((item) => item.id == due).completedAt,
          isNotNull);
    });

    test('filters saved references and active reminders by room', () async {
      await messages.saveMessage('room-a', 'saved-a');
      await messages.saveMessage('room-b', 'saved-b');
      final active = await messages.setReminder(
          roomId: 'room-a', messageId: 'remind-a', dueAt: now);
      await messages.setReminder(
          roomId: 'room-b', messageId: 'remind-b', dueAt: now);
      final completed = await messages.setReminder(
          roomId: 'room-a', messageId: 'done-a', dueAt: now);
      await messages.completeReminder(completed);

      expect(messages.savedForRoom('room-a').map((item) => item.messageId),
          ['saved-a']);
      expect(
          messages
              .activeRemindersForRoom('room-a')
              .map((item) => item.id),
          [active]);
    });

    test('removing a saved message also removes its reminders', () async {
      await messages.saveMessage('room-1', 'message-1');
      await messages.setReminder(
          roomId: 'room-1', messageId: 'message-1', dueAt: now);
      await messages.setReminder(
          roomId: 'room-1', messageId: 'message-2', dueAt: now);

      await messages.removeSavedMessage('room-1', 'message-1');

      expect(messages.savedMessages, isEmpty);
      expect(messages.reminders, hasLength(1));
      expect(messages.reminders.single.messageId, 'message-2');
    });

    test('rejects empty IDs', () {
      expect(() => messages.saveMessage('', 'message-1'), throwsArgumentError);
    });
  });
}
