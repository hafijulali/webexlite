import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

/// Small account-scoped adapter. The app binds this to an existing local store.
class SavedMessagesStorePort {
  const SavedMessagesStorePort({required this.read, required this.write});

  final Object? Function(String key) read;
  final Future<void> Function(String key, Object value) write;
}

@immutable
class SavedMessageReference {
  const SavedMessageReference({
    required this.roomId,
    required this.messageId,
    required this.savedAt,
  });

  final String roomId;
  final String messageId;
  final DateTime savedAt;

  Map<String, Object> toJson() => {
        'roomId': roomId,
        'messageId': messageId,
        'savedAt': savedAt.toUtc().toIso8601String(),
      };

  static SavedMessageReference? fromJson(Object? value) {
    if (value is! Map ||
        value['roomId'] is! String ||
        value['messageId'] is! String ||
        value['savedAt'] is! String) {
      return null;
    }
    final roomId = value['roomId'] as String;
    final messageId = value['messageId'] as String;
    final savedAt = DateTime.tryParse(value['savedAt'] as String);
    if (roomId.isEmpty || messageId.isEmpty || savedAt == null) return null;
    return SavedMessageReference(
      roomId: roomId,
      messageId: messageId,
      savedAt: savedAt.toUtc(),
    );
  }
}

@immutable
class FollowUpReminder {
  const FollowUpReminder({
    required this.id,
    required this.roomId,
    required this.messageId,
    required this.dueAt,
    required this.createdAt,
    this.note = '',
    this.completedAt,
  });

  final String id;
  final String roomId;
  final String messageId;
  final DateTime dueAt;
  final DateTime createdAt;
  final String note;
  final DateTime? completedAt;

  bool isDueAt(DateTime time) =>
      completedAt == null && !dueAt.isAfter(time.toUtc());

  FollowUpReminder complete(DateTime time) => FollowUpReminder(
        id: id,
        roomId: roomId,
        messageId: messageId,
        dueAt: dueAt,
        createdAt: createdAt,
        note: note,
        completedAt: time.toUtc(),
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'roomId': roomId,
        'messageId': messageId,
        'dueAt': dueAt.toUtc().toIso8601String(),
        'createdAt': createdAt.toUtc().toIso8601String(),
        'note': note,
        'completedAt': completedAt?.toUtc().toIso8601String(),
      };

  static FollowUpReminder? fromJson(Object? value) {
    if (value is! Map ||
        value['id'] is! String ||
        value['roomId'] is! String ||
        value['messageId'] is! String ||
        value['dueAt'] is! String ||
        value['createdAt'] is! String) {
      return null;
    }
    final id = value['id'] as String;
    final roomId = value['roomId'] as String;
    final messageId = value['messageId'] as String;
    final dueAt = DateTime.tryParse(value['dueAt'] as String);
    final createdAt = DateTime.tryParse(value['createdAt'] as String);
    final completedAt = value['completedAt'] == null
        ? null
        : value['completedAt'] is String
            ? DateTime.tryParse(value['completedAt'] as String)
            : null;
    if (id.isEmpty ||
        roomId.isEmpty ||
        messageId.isEmpty ||
        dueAt == null ||
        createdAt == null ||
        (value['completedAt'] != null && completedAt == null) ||
        (value['note'] != null && value['note'] is! String)) {
      return null;
    }
    return FollowUpReminder(
      id: id,
      roomId: roomId,
      messageId: messageId,
      dueAt: dueAt.toUtc(),
      createdAt: createdAt.toUtc(),
      note: value['note'] as String? ?? '',
      completedAt: completedAt?.toUtc(),
    );
  }
}

/// Stores only stable message references and user-authored reminder metadata.
/// Message content, credentials, and Webex account data are never copied here.
class SavedMessages {
  SavedMessages({
    required this.accountId,
    required this.store,
    DateTime Function()? clock,
    Uuid uuid = const Uuid(),
  })  : _clock = clock ?? DateTime.now,
        _uuid = uuid {
    if (accountId.trim().isEmpty) {
      throw ArgumentError.value(accountId, 'accountId');
    }
  }

  static const storageKey = 'saved_messages_and_reminders_v1';
  final String accountId;
  final SavedMessagesStorePort store;
  final DateTime Function() _clock;
  final Uuid _uuid;
  Future<void> _writes = Future.value();

  List<SavedMessageReference> get savedMessages {
    final result = <SavedMessageReference>[
      for (final value in _read()['saved'].values)
        if (SavedMessageReference.fromJson(value) case final reference?)
          reference,
    ];
    result.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return List.unmodifiable(result);
  }

  List<FollowUpReminder> get reminders {
    final result = <FollowUpReminder>[
      for (final value in _read()['reminders'].values)
        if (FollowUpReminder.fromJson(value) case final reminder?) reminder,
    ];
    result.sort((a, b) => a.dueAt.compareTo(b.dueAt));
    return List.unmodifiable(result);
  }

  /// Saved message references for one room, newest saved first.
  List<SavedMessageReference> savedForRoom(String roomId) =>
      List.unmodifiable(savedMessages.where((item) => item.roomId == roomId));

  /// Incomplete reminders for one room, earliest deadline first.
  List<FollowUpReminder> activeRemindersForRoom(String roomId) =>
      List.unmodifiable(reminders.where((item) =>
          item.roomId == roomId && item.completedAt == null));

  List<FollowUpReminder> dueReminders([DateTime? at]) =>
      reminders.where((reminder) => reminder.isDueAt(at ?? _clock())).toList();

  Future<void> saveMessage(String roomId, String messageId) {
    _requireIds(roomId, messageId);
    final key = _messageKey(roomId, messageId);
    return _update((data) {
      data['saved'][key] = SavedMessageReference(
        roomId: roomId,
        messageId: messageId,
        savedAt: _clock().toUtc(),
      ).toJson();
    });
  }

  Future<void> removeSavedMessage(String roomId, String messageId) {
    _requireIds(roomId, messageId);
    final key = _messageKey(roomId, messageId);
    return _update((data) {
      data['saved'].remove(key);
      data['reminders'].removeWhere((_, value) =>
          value is Map &&
          value['roomId'] == roomId &&
          value['messageId'] == messageId);
    });
  }

  Future<String> setReminder({
    required String roomId,
    required String messageId,
    required DateTime dueAt,
    String note = '',
  }) async {
    _requireIds(roomId, messageId);
    final id = _uuid.v4();
    await _update((data) {
      data['reminders'][id] = FollowUpReminder(
        id: id,
        roomId: roomId,
        messageId: messageId,
        dueAt: dueAt.toUtc(),
        createdAt: _clock().toUtc(),
        note: note,
      ).toJson();
    });
    return id;
  }

  Future<void> completeReminder(String id) => _update((data) {
        final current = FollowUpReminder.fromJson(data['reminders'][id]);
        if (current != null) {
          data['reminders'][id] = current.complete(_clock()).toJson();
        }
      });

  Future<void> removeReminder(String id) => _update((data) {
        data['reminders'].remove(id);
      });

  Future<void> get drain => _writes;

  Map<String, dynamic> _read() {
    final raw = store.read(storageKey);
    if (raw is! Map || raw['version'] != 1 || raw['accountId'] != accountId) {
      return {'saved': <String, dynamic>{}, 'reminders': <String, dynamic>{}};
    }
    return {
      'saved': _stringMap(raw['saved']),
      'reminders': _stringMap(raw['reminders']),
    };
  }

  Future<void> _update(void Function(Map<String, dynamic>) mutate) {
    final operation = _writes.then((_) async {
      final data = _read();
      mutate(data);
      await store.write(storageKey, {
        'version': 1,
        'accountId': accountId,
        'saved': data['saved'],
        'reminders': data['reminders'],
      });
    });
    _writes =
        operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return operation;
  }

  static Map<String, dynamic> _stringMap(Object? value) => value is Map
      ? {
          for (final entry in value.entries)
            if (entry.key is String) entry.key as String: entry.value,
        }
      : <String, dynamic>{};

  static String _messageKey(String roomId, String messageId) =>
      jsonEncode([roomId, messageId]);

  static void _requireIds(String roomId, String messageId) {
    if (roomId.trim().isEmpty || messageId.trim().isEmpty) {
      throw ArgumentError('Room and message IDs are required');
    }
  }
}
