import 'package:flutter/foundation.dart';

class ChatNotificationStore {
  const ChatNotificationStore({required this.read, required this.write});
  final Object? Function(String key) read;
  final Future<void> Function(String key, Object value) write;
}

/// Persistent content-alert choices keyed by verified Webex person and room IDs.
/// A room's explicit choice overrides its account default in both directions.
/// OS permission and explicit test notifications are independent of these choices.
class ChatNotificationPreferences extends ChangeNotifier {
  ChatNotificationPreferences({required this.read, required this.write,
    this.storeForAccount});
  final Object? Function(String key) read;
  final Future<void> Function(String key, Object value) write;
  final ChatNotificationStore Function(String accountId)? storeForAccount;
  static const storageKey = 'chat_notification_preferences_v1';
  Future<void> _writes = Future.value();
  Future<void> get drain => _writes;

  ChatNotificationStore _store(String accountId) =>
      storeForAccount?.call(accountId) ?? ChatNotificationStore(read: read, write: write);

  Map<String, Map<String, Object>> _snapshot(ChatNotificationStore store) {
    final stored = store.read(storageKey);
    final result = <String, Map<String, Object>>{};
    if (stored is! Map) return result;
    for (final account in stored.entries) {
      if (account.key is! String || account.value is! Map) continue;
      final value = account.value as Map;
      final rooms = value['rooms'];
      result[account.key as String] = {
        'enabled': value['enabled'] is bool ? value['enabled'] as bool : true,
        'rooms': <String, bool>{
          if (rooms is Map)
            for (final room in rooms.entries)
              if (room.key is String && room.value is bool)
                room.key as String: room.value as bool,
        },
      };
    }
    return result;
  }

  Map<String, Object> accountSnapshot(String accountId) =>
      _snapshot(_store(accountId))[accountId] ?? const {};

  bool globalEnabled(String accountId) =>
      _snapshot(_store(accountId))[accountId]?['enabled'] as bool? ?? true;

  bool effectiveEnabled(String accountId, String roomId) =>
      roomOverride(accountId, roomId) ?? globalEnabled(accountId);

  bool? roomOverride(String accountId, String roomId) =>
      (_snapshot(_store(accountId))[accountId]?['rooms'] as Map<String, bool>?)?[roomId];

  Future<void> _update(
      String accountId, void Function(Map<String, Object> account) update) {
    // Capture ownership at enqueue, not when an earlier write later completes.
    final store = _store(accountId);
    final operation = _writes.then((_) async {
      // Read at execution time: concurrent account/room edits cannot overwrite
      // an earlier accepted snapshot, and restored storage is immediately used.
      final snapshot = _snapshot(store);
      final account = snapshot.putIfAbsent(
          accountId, () => {'enabled': true, 'rooms': <String, bool>{}});
      update(account);
      await store.write(storageKey, snapshot);
      notifyListeners();
    });
    _writes =
        operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return operation;
  }

  Future<void> setGlobalEnabled(String accountId, bool enabled) =>
      _update(accountId, (account) => account['enabled'] = enabled);

  Future<void> setRoomEnabled(String accountId, String roomId, bool? enabled) =>
      _update(accountId, (account) {
        final rooms = account['rooms'] as Map<String, bool>;
        if (enabled == null) {
          rooms.remove(roomId);
        } else {
          rooms[roomId] = enabled;
        }
      });
}
