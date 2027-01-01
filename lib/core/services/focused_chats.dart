import '../../init.dart'
    show
        accountPreferencesDatabase,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery;

const _key = 'focusedChats.v1';

Future<void> recordFocusedChat(String roomId, {bool sent = false}) async {
  final store = accountPreferencesDatabase;
  if (store == null ||
      !store.isOpen ||
      roomId.isEmpty ||
      databaseRestoreInProgress.value ||
      databaseRestoreNeedsRecovery) {
    return;
  }
  final days = _readActivity();
  final today = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 86400000;
  days.removeWhere((day, _) => day <= today - 30);
  final activity = days.putIfAbsent(today, () => {});
  final previous = activity[roomId] ?? 0;
  activity[roomId] = sent ? previous + 6 : previous | 1;
  await store.put(_key, {
    for (final entry in days.entries) entry.key.toString(): entry.value,
  });
}

Map<String, int> focusedChatScores() {
  final today = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 86400000;
  final scores = <String, int>{};
  for (final entry in _readActivity().entries) {
    final age = today - entry.key;
    if (age < 0 || age >= 30) continue;
    for (final room in entry.value.entries) {
      scores.update(room.key, (score) => score + room.value * (30 - age),
          ifAbsent: () => room.value * (30 - age));
    }
  }
  return scores;
}

Map<int, Map<String, int>> _readActivity() {
  final store = accountPreferencesDatabase;
  final raw = store != null && store.isOpen ? store.get(_key) : null;
  if (raw is! Map) return {};
  return {
    for (final entry in raw.entries)
      if (int.tryParse(entry.key.toString()) case final day?)
        if (entry.value is Map)
          day: {
            for (final room in (entry.value as Map).entries)
              if (room.key is String && room.value is int)
                room.key as String: room.value as int,
          },
  };
}
