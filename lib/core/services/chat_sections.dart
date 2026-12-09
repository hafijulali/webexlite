import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/rooms/model.dart';

import '../../init.dart';

// Increment on both edges so a dialog opened before a completed restore is stale.
int _restoreEpoch = 0;
int _nextSectionIncarnation = 0;
bool _watchingRestore = false;
int get _currentRestoreEpoch {
  if (!_watchingRestore) {
    databaseRestoreInProgress.addListener(() => _restoreEpoch++);
    _watchingRestore = true;
  }
  return _restoreEpoch;
}

class ChatSection {
  const ChatSection(this.id, this.name, List<Room> rooms, [this._incarnation])
      : _rooms = rooms,
        _savedRooms = null;

  const ChatSection._saved(
      this.id, this.name, this._savedRooms, this._incarnation)
      : _rooms = null;

  final String id;
  final String name;
  final List<Room>? _rooms;
  final Map<dynamic, dynamic>? _savedRooms;
  final Object? _incarnation;

  Iterable<dynamic> get roomValues =>
      _savedRooms?.values ?? _rooms?.map((room) => room.toJson()) ?? const [];

  List<Room> get rooms {
    final rooms = _rooms;
    if (rooms != null) return rooms;
    final result = <Room>[];
    for (final raw in roomValues) {
      if (raw is! Map) continue;
      try {
        result.add(Room.fromJson(raw.cast<String, dynamic>()));
      } catch (_) {/* Ignore malformed saved rooms. */}
    }
    return result;
  }
}

/// A short-lived handle bound to the account that opened a dialog or menu.
class ChatSections {
  ChatSections.capture()
      : box = accountPreferencesDatabase,
        _generation = currentAccountGeneration,
        _restore = _currentRestoreEpoch;

  static const storageKey = 'chat_sections_v1';
  final Box<dynamic>? box;
  final int _generation;
  final int _restore;

  bool get isCurrent =>
      box != null &&
      box!.isOpen &&
      identical(box, accountPreferencesDatabase) &&
      _generation == currentAccountGeneration &&
      _restore == _restoreEpoch &&
      !databaseRestoreInProgress.value;

  Map<String, dynamic> _snapshot() {
    if (!isCurrent) return {};
    final value = box!.get(storageKey);
    return value is Map
        ? {
            for (final entry in value.entries)
              if (entry.key is String) entry.key as String: entry.value
          }
        : {};
  }

  List<ChatSection> get sections {
    final result = <ChatSection>[];
    for (final entry in _snapshot().entries) {
      final value = entry.value;
      if (value is! Map || value['name'] is! String) continue;
      final rooms = value['rooms'];
      result.add(ChatSection._saved(entry.key, value['name'] as String,
          rooms is Map ? rooms : null, value['incarnation']));
    }
    return result;
  }

  Future<String> create(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw const FormatException('Enter a section name.');
    final id = trimmed.toLowerCase();
    if (_isBuiltIn(id)) {
      throw const FormatException(
          'Choose a name other than All, Favorites or Unread.');
    }
    if (trimmed.length > 60) {
      throw const FormatException('Use 60 characters or fewer.');
    }
    final data = _snapshot();
    if (data.containsKey(id)) {
      throw const FormatException('A section with this name already exists.');
    }
    data[id] = {
      'name': trimmed,
      'rooms': <String, dynamic>{},
      'incarnation':
          '${DateTime.now().microsecondsSinceEpoch}-${_nextSectionIncarnation++}',
    };
    await _save(data);
    return id;
  }

  Future<void> setRoom(String id, Room room, {required bool included}) async {
    final data = _snapshot();
    final section = data[id];
    if (section is! Map) throw StateError('Section is no longer available.');
    final rooms = section['rooms'];
    final saved =
        rooms is Map ? Map<String, dynamic>.from(rooms) : <String, dynamic>{};
    if (included) {
      saved[room.id] = room.toJson();
    } else {
      saved.remove(room.id);
    }
    data[id] = {...section, 'rooms': saved};
    await _save(data);
  }

  static bool _isBuiltIn(String id) =>
      const ['all', 'favorites', 'unread', '+'].contains(id.toLowerCase());

  Future<void> delete(ChatSection section) async {
    if (!isCurrent) throw StateError('Section storage is unavailable.');
    final data = _snapshot();
    final current = data[section.id];
    if (_isBuiltIn(section.id) ||
        current is! Map ||
        current['incarnation'] != section._incarnation) {
      throw StateError('Section is no longer available.');
    }
    data.remove(section.id);
    await _save(data);
  }

  Future<void> _save(Map<String, dynamic> data) async {
    if (!isCurrent) throw StateError('Section storage is unavailable.');
    await box!.put(storageKey, data);
  }
}
