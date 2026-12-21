import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:hive_ce/hive.dart';

import 'android_storage_budget.dart';
import 'database_capacity.dart';
import 'history_storage.dart';
import 'history_storage_guard_stub.dart'
    if (dart.library.io) 'history_storage_guard_native.dart';

/// The latest in-memory state exceeded a durable unread admission limit.
class UnreadSnapshotLimit extends FormatException {
  const UnreadSnapshotLimit(super.message);
}

/// Exact unread snapshots live in separate, bounded native Hive files.
/// Preferences contain the committed pointer and small badge metadata.
class UnreadRoomSnapshots {
  UnreadRoomSnapshots(this._history);

  static const metadataPrefix = 'local-unread-v3:';
  static const _legacyPrefix = 'local-unread-v2:';
  static const _payloadKey = 'payload';
  static const maxSegmentBytes = 1024 * 1024;
  static const _maxPayloadBytes = maxSegmentBytes - 128;
  static const _maxExactBytes = 128 * 1024;

  static final _accountPreferences = RegExp(r'^acct_[a-f0-9]{32}_preferences$');
  static final _shaKey = RegExp(r'^[A-Za-z0-9_-]{43}=$');
  static final _banks = Expando<Map<String, Future<void>>>();

  final HistoryStorage _history;

  static bool isHeader(dynamic raw, String roomId) =>
      roomId.isNotEmpty &&
      raw is Map &&
      raw['version'] == 3 &&
      raw['roomId'] == roomId &&
      raw['hasUnread'] is bool &&
      raw['revision'] is String &&
      _shaKey.hasMatch(raw['revision'] as String) &&
      raw['bank'] is int &&
      (raw['bank'] == 0 || raw['bank'] == 1) &&
      (!raw.containsKey('exact') || raw['exact'] is Map);

  static bool matchesLegacy(Map header, Map legacyPayload) {
    try {
      return legacyPayload['roomId'] == header['roomId'] &&
          legacyPayload['version'] == 2 &&
          _payloadMatches(header, legacyPayload) &&
          _digest(_canonical(legacyPayload, _maxPayloadBytes)) ==
              header['revision'];
    } on FormatException {
      return false;
    }
  }

  Future<Map?> read(String preferencesName, String key, Map header) async {
    try {
      return await _read(preferencesName, key, header);
    } catch (_) {
      // Keep the committed badge and exact pointer if this room is damaged.
      return null;
    }
  }

  Future<void> publish(
    Box<dynamic> preferences,
    String key,
    Map<String, dynamic> payload, {
    required bool hasUnread,
    Map<String, dynamic>? exact,
    required bool Function() isCurrent,
  }) =>
      _history.runExclusive(() async {
        if (!isCurrent() || !preferences.isOpen) return;
        final roomId = payload['roomId'];
        if (roomId is! String ||
            payload['version'] != 2 ||
            !_badgeMatches({'hasUnread': hasUnread}, payload)) {
          throw const FormatException('Invalid unread room payload.');
        }
        final bytes = _canonical(payload, _maxPayloadBytes);
        final revision = _digest(bytes);
        final compact = exact == null ? null : _boundedExact(exact);
        if (compact != null &&
            (_exactTargets(compact)!.isNotEmpty != hasUnread)) {
          throw const FormatException(
              'Unread badge disagrees with exact state.');
        }
        final prior = preferences.get(key);
        if (prior != null && !isHeader(prior, roomId)) {
          throw const FormatException(
              'Invalid existing unread snapshot pointer.');
        }
        final previous = prior as Map?;
        if (previous != null &&
            previous['revision'] == revision &&
            const DeepCollectionEquality().equals(previous['exact'], compact) &&
            await read(preferences.name, key, previous) != null) {
          return;
        }
        if (!isCurrent() || !preferences.isOpen) return;
        final bank = previous == null ? 0 : 1 - (previous['bank'] as int);
        final header = <String, dynamic>{
          'version': 3,
          'roomId': roomId,
          'hasUnread': hasUnread,
          'revision': revision,
          'bank': bank,
          if (compact != null) 'exact': compact,
        };
        final name = _bankName(preferences.name, key, header);

        // Reuse the inactive file. The published header and its bank stay
        // unchanged until the new bank is flushed and verified on reopen.
        await reserveAndroidStorage(
            projectedHiveAppend({_payloadKey: bytes}, activeDatabaseByteLimit),
            () async {
          if (!isCurrent() || !preferences.isOpen) return;
          await _useBank(
              name,
              (box) async {
                if (!isCurrent() || !preferences.isOpen) return;
                await box.clear();
                await box.put(_payloadKey, bytes);
                await box.flush();
              },
              create: true,
              canReplaceDamaged: () {
                return previous != null && isCurrent() && preferences.isOpen;
              });
        });
        if (!isCurrent() || !preferences.isOpen) return;
        if (await _read(preferences.name, key, header) == null) {
          throw const FormatException('Unread snapshot could not be verified.');
        }
        if (!isCurrent() || !preferences.isOpen) return;
        await preferences.put(key, header);
        await preferences.flush();
      });

  /// Commit an exact-state update whose previews are already covered by the
  /// current immutable payload. The previous bank and digest remain valid.
  Future<bool> updateExact(
    Box<dynamic> preferences,
    String key,
    Map<String, dynamic> exact, {
    required bool Function() isCurrent,
  }) =>
      _history.runExclusive(() async {
        if (!isCurrent() || !preferences.isOpen) return false;
        final previous = preferences.get(key);
        final roomId = previous is Map ? previous['roomId'] : null;
        if (roomId is! String || !isHeader(previous, roomId)) return false;
        final header = previous as Map;
        _bankName(preferences.name, key, header);
        final former = _exactTargets(header['exact']);
        final wanted = _exactTargets(exact);
        if (former == null ||
            wanted == null ||
            former.isNotEmpty != header['hasUnread'] ||
            wanted.entries.any((entry) => former[entry.key] != entry.value)) {
          return false;
        }
        final compact = _boundedExact(exact);
        if (const DeepCollectionEquality().equals(header['exact'], compact)) {
          return true;
        }
        if (!isCurrent() || !preferences.isOpen) return false;
        await preferences.put(key, {
          ...header,
          'hasUnread': wanted.isNotEmpty,
          'exact': compact,
        });
        await preferences.flush();
        return true;
      });

  /// Materialize room records into the existing portable v2 preferences.
  /// The live v2 records and v3 headers remain untouched.
  Future<Map<dynamic, dynamic>> portableSnapshot(
    String preferencesName,
    Map<dynamic, dynamic> values,
    HistorySnapshotBudget budget,
  ) async {
    final portable = Map<dynamic, dynamic>.of(values);
    for (final entry in values.entries) {
      final key = entry.key;
      if (key is! String || !key.startsWith(metadataPrefix)) continue;
      final header = entry.value;
      final roomId = header is Map ? header['roomId'] : null;
      if (roomId is! String || !isHeader(header, roomId)) {
        throw const FormatException('Invalid unread snapshot pointer.');
      }
      final legacyKey = '$_legacyPrefix${key.substring(metadataPrefix.length)}';
      final former = values[legacyKey];
      if (header is! Map) {
        throw const FormatException('Invalid unread snapshot pointer.');
      }
      _bankName(preferencesName, key, header);
      final exact = header['exact'];
      if (exact != null) {
        final targets = _exactTargets(exact);
        if (targets == null || targets.isNotEmpty != header['hasUnread']) {
          throw const FormatException('Invalid exact unread state.');
        }
        final payload = targets.isEmpty
            ? null
            : await _read(preferencesName, key, header, budget);
        portable[legacyKey] =
            _portableExact(roomId, exact as Map, targets, payload, former);
      } else {
        final payload = await _read(preferencesName, key, header, budget);
        if (payload != null) {
          portable[legacyKey] = payload;
        } else if (former is! Map || !matchesLegacy(header, former)) {
          throw const FormatException('Unread snapshot could not be exported.');
        }
      }
      portable.remove(key);
    }
    return portable;
  }

  Future<Map?> _read(String preferencesName, String key, Map header,
      [HistorySnapshotBudget? budget]) async {
    final name = _bankName(preferencesName, key, header);
    return _useBank<Map?>(name, (box) async {
      final raw = budget == null
          ? await box.get(_payloadKey)
          : (await budget.read(box))[_payloadKey];
      if (raw is! Uint8List ||
          raw.length > _maxPayloadBytes ||
          _digest(raw) != header['revision']) {
        return null;
      }
      final value = jsonDecode(utf8.decode(raw));
      if (value is! Map ||
          value['roomId'] != header['roomId'] ||
          value['version'] != 2 ||
          !_payloadMatches(header, value)) {
        return null;
      }
      return value;
    });
  }

  static Map<String, dynamic> _boundedExact(Map<String, dynamic> exact) {
    final bytes = _canonical(exact, _maxExactBytes);
    if (_exactTargets(exact) == null) {
      throw const FormatException('Invalid exact unread state.');
    }
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  static Map? _exactTargets(dynamic exact) {
    if (exact is! Map ||
        exact['version'] != 2 ||
        exact['checked'] is! int ||
        exact['incoming'] is! int ||
        exact['read'] is! int ||
        (exact['activity'] != null && exact['activity'] is! String) ||
        (exact['recovery'] != null && exact['recovery'] is! Map)) {
      return null;
    }
    final targets = exact['targets'];
    if (!_isVersions(targets) || !_isVersions(exact['seen'])) return null;
    return targets as Map;
  }

  static bool _isVersions(dynamic value) =>
      value is Map &&
      value.length <= 65536 &&
      value.entries.every((entry) => entry.key is String && entry.value is int);

  static Map<String, dynamic> _portableExact(
    String roomId,
    Map exact,
    Map targets,
    Map? payload,
    dynamic former,
  ) {
    final previews = <String, dynamic>{};
    for (final entry in targets.entries) {
      final preview =
          _matchingPreview(payload, roomId, entry.key, entry.value) ??
              _matchingPreview(former, roomId, entry.key, entry.value);
      if (preview == null) {
        throw const FormatException('Unread snapshot could not be exported.');
      }
      previews[entry.key as String] = preview;
    }
    return {
      'roomId': roomId,
      'version': 2,
      'activity': exact['activity'],
      'checked': exact['checked'],
      'incoming': exact['incoming'],
      'read': exact['read'],
      'seen': exact['seen'],
      if (exact['recovery'] != null) 'recovery': exact['recovery'],
      'unread': previews,
    };
  }

  static Map? _matchingPreview(
      dynamic source, String roomId, dynamic id, dynamic version) {
    if (source is! Map || source['roomId'] != roomId) return null;
    final unread = source['unread'];
    final preview = unread is Map ? unread[id] : null;
    if (preview is! Map ||
        preview['id'] != id ||
        preview['roomId'] != roomId ||
        preview['roomType'] is! String ||
        preview['personId'] is! String ||
        (preview['personId'] as String).isEmpty) {
      return null;
    }
    int? micros(dynamic value) => value is String
        ? DateTime.tryParse(value)?.microsecondsSinceEpoch
        : null;
    final created = micros(preview['created']);
    return created != null && (micros(preview['updated']) ?? created) == version
        ? preview
        : null;
  }

  // An overlay may change the badge while its immutable payload retains
  // previously acknowledged previews. Digest and room identity still match.
  static bool _payloadMatches(Map header, Map payload) =>
      payload['unread'] is Map &&
      (header['exact'] is Map || _badgeMatches(header, payload));

  static bool _badgeMatches(Map header, Map payload) {
    final unread = payload['unread'];
    return unread is Map && header['hasUnread'] == unread.isNotEmpty;
  }

  static String _bankName(String preferencesName, String key, Map header) {
    final roomId = header['roomId'];
    final parts = key.split(':');
    if (!_accountPreferences.hasMatch(preferencesName) ||
        !key.startsWith(metadataPrefix) ||
        parts.length != 3 ||
        !_shaKey.hasMatch(parts[1]) ||
        roomId is! String ||
        !isHeader(header, roomId) ||
        parts[2] != _digest(utf8.encode(roomId))) {
      throw const FormatException('Invalid unread snapshot scope.');
    }
    final id = const DartSha256().hashSync(utf8.encode(key)).bytes;
    final hex = id.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return '${preferencesName}_unread_${hex}_${header['bank']}';
  }

  Future<T?> _useBank<T>(
    String name,
    Future<T> Function(LazyBox<dynamic>) action, {
    bool create = false,
    bool Function()? canReplaceDamaged,
  }) async {
    final directory = _history.directory;
    if (directory == null) {
      throw const FormatException('Native unread storage is unavailable.');
    }
    final operations = _banks[_history] ??= {};
    final previous = operations[name] ?? Future<void>.value();
    final result = previous.then<T?>((_) async {
      try {
        final usage = await validateHistoryFile(directory, name,
            fileBytes: maxSegmentBytes,
            recordBytes: maxSegmentBytes,
            maxFrames: 1,
            checkChecksum: true);
        if (usage.bytes == 0 && !create) return null;
      } on FormatException {
        if (!create) return null;
        if (canReplaceDamaged?.call() != true) rethrow;
        // A valid committed pointer selects the other bank. Only a damaged,
        // unreferenced bank can be discarded to recover interrupted staging.
        await Hive.deleteBoxFromDisk(name, path: directory);
      }
      final box = await Hive.openLazyBox<dynamic>(name,
          path: directory,
          crashRecovery: false,
          compactionStrategy: (_, __) => false);
      try {
        return await action(box);
      } finally {
        await box.close();
      }
    });
    final finished =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    operations[name] = finished;
    try {
      return await result;
    } finally {
      if (identical(operations[name], finished)) operations.remove(name);
    }
  }

  static String _digest(List<int> bytes) =>
      base64UrlEncode(const DartSha256().hashSync(bytes).bytes);

  static Uint8List _canonical(Map value, int byteLimit) {
    var nodes = 65536;
    var characters = byteLimit;
    dynamic normalize(dynamic value, int depth) {
      if (depth > 32 || --nodes < 0) {
        throw const UnreadSnapshotLimit(
            'Unread snapshot exceeds its value budget.');
      }
      if (value is String) {
        characters -= value.length;
        if (characters < 0) {
          throw const UnreadSnapshotLimit(
              'Unread snapshot exceeds its byte budget.');
        }
        return value;
      }
      if (value == null ||
          value is bool ||
          value is int ||
          value is double && value.isFinite) {
        return value;
      }
      if (value is List) {
        if (value.length > nodes) {
          throw const UnreadSnapshotLimit(
              'Unread snapshot exceeds its value budget.');
        }
        return value.map((item) => normalize(item, depth + 1)).toList();
      }
      if (value is Map) {
        if (value.length > nodes ~/ 2) {
          throw const UnreadSnapshotLimit(
              'Unread snapshot exceeds its value budget.');
        }
        final keys = value.keys.whereType<String>().toList()..sort();
        if (keys.length == value.length) {
          return {
            for (final key in keys)
              normalize(key, depth + 1) as String:
                  normalize(value[key], depth + 1),
          };
        }
      }
      throw const FormatException('Unsupported unread snapshot value.');
    }

    final bytes = utf8.encode(jsonEncode(normalize(value, 0)));
    if (bytes.length > byteLimit) {
      throw const UnreadSnapshotLimit(
          'Unread snapshot exceeds its byte budget.');
    }
    return bytes;
  }
}
