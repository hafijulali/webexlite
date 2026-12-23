import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:hive_ce/hive.dart';

import '../accounts/account_storage.dart';
import 'automatic_database_recovery.dart';
import 'database_capacity.dart';
import 'android_storage_budget.dart';
import 'history_segments.dart';
import 'legacy_database_policy.dart';
import 'history_storage_limits.dart';
import 'protected_database_box.dart';
import 'hive_capacity_stub.dart'
    if (dart.library.io) 'hive_capacity_native.dart' show guardHiveOpen;

import 'history_storage_guard_stub.dart'
    if (dart.library.io) 'history_storage_guard_native.dart';

/// A native preflight failure for a derived projection. A failed write to an
/// admitted projection must remain distinguishable from an unreadable file.
class HistoryProjectionRejected extends FormatException {
  const HistoryProjectionRejected(super.message);
}

/// Opens the original Hive history boxes only on demand. Registration is
/// shared across UI scopes and explicit backup operations.
class HistoryStorage {
  HistoryStorage(this.directory, {this.segmentRecords = false});

  final String? directory;
  final bool segmentRecords;
  final _segmented = <String, SegmentedHistoryBox>{};
  static const _inboxBytes = 8 * 1024 * 1024;
  static const _inboxFrames = 16384;
  static const _inboxCompactAt = 2 * 1024 * 1024;
  static const _inboxRescanBytes = 256 * 1024;

  static bool _isInboxProjection(String name) =>
      name == 'rooms_inbox' ||
      (name.startsWith('acct_') && name.endsWith('_rooms_inbox'));
  final _opened = <String, Future<BoxBase<dynamic>>>{};
  final _usage = <String, HistoryFileUsage>{};
  final _nextInboxScanAt = <String, int>{};
  final _inboxCompactions = <String, Future<void>>{};
  Future<void> _pendingWrites = Future<void>.value();

  Future<T> runExclusive<T>(Future<T> Function() action) {
    final result = _pendingWrites.then((_) {
      databaseRecovery?.checkAccess();
      return action();
    });
    _pendingWrites =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  /// Resolve a logical namespace for runtime or portable backup. Native
  /// segments never open the original journal until a legacy key is needed.
  Future<BoxBase<dynamic>> openLogical(String name,
      {bool legacyMetadata = false}) async {
    databaseRecovery?.checkAccess();
    final path = directory;
    if (!segmentRecords || path == null || _isInboxProjection(name)) {
      return open(name, legacyMetadata: legacyMetadata);
    }
    final existing = _segmented[name];
    if (existing != null && existing.isOpen) return existing;
    return _segmented[name] = openSegmentedHistory(path, name, () async {
      if (!Hive.isBoxOpen(name) && !await Hive.boxExists(name, path: path)) {
        return null;
      }
      return open(name, legacyMetadata: legacyMetadata);
    });
  }

  Future<BoxBase<dynamic>> open(String name,
      {bool legacyMetadata = false}) async {
    databaseRecovery?.checkAccess();
    final pending = _opened[name] ??= _openRetryable(name, legacyMetadata);
    final box = await pending;
    databaseRecovery?.checkAccess();
    if (box.isOpen) return box;
    if (identical(_opened[name], pending)) _opened.remove(name);
    return open(name, legacyMetadata: legacyMetadata);
  }

  Future<BoxBase<dynamic>> _openRetryable(
      String name, bool legacyMetadata) async {
    try {
      final result = await _open(name, legacyMetadata: legacyMetadata);
      databaseRecovery?.checkAccess();
      return result;
    } catch (_) {
      _opened.remove(name);
      rethrow;
    }
  }

  /// Run before starting cache writers, under exclusive profile ownership.
  /// Mask legacy downloads as well as current records so they cannot reappear.
  Future<void> clearDownloadedChatCache({String? accountUid}) =>
      runExclusive(() async {
        if (accountUid == null) requireLegacyDatabases();
        final root = directory;
        if (root == null || !segmentRecords) {
          throw UnsupportedError('Native chat cache recovery is unavailable.');
        }
        String namespace(String name) => accountUid == null
            ? name
            : AccountStorage.namespace(accountUid, name);

        final roomName = namespace('rooms');
        final messageName = namespace('messages');
        final inboxName = namespace(AccountStorage.roomsInboxName);
        if ([roomName, messageName, inboxName].any(Hive.isBoxOpen) ||
            [roomName, messageName].any(_segmented.containsKey)) {
          throw StateError('Chat caches must be closed before recovery.');
        }
        final rooms = await openLogical(roomName, legacyMetadata: true)
            as SegmentedHistoryBox;
        final messages = await openLogical(messageName) as SegmentedHistoryBox;
        // Enumerate both before touching either one. An unreadable mixed journal
        // cannot establish which of its legacy keys were downloaded history.
        final roomKeys = await rooms.logicalKeys();
        final messageKeys = await messages.logicalKeys();
        await quarantineHistoryProjection(root, inboxName);
        await rooms.mask(roomKeys.whereType<String>().where((key) =>
            const {
              'rooms',
              'rooms_next_link',
              'rooms_cached_at',
              'inbox.v1.cold-index'
            }.contains(key) ||
            key.startsWith('inbox.v1.room:')));
        await messages.mask(_downloadedMessageKeys(messageKeys));
      });

  Future<BoxBase<dynamic>> _open(String name,
      {required bool legacyMetadata}) async {
    if (Hive.isBoxOpen(name)) {
      try {
        return directory == null
            ? Hive.box<dynamic>(name)
            : guardHiveBox(Hive.box<dynamic>(name));
      } on HiveError {
        return directory == null
            ? Hive.lazyBox<dynamic>(name)
            : guardHiveBox(Hive.lazyBox<dynamic>(name));
      }
    }
    if (directory case final String path) {
      try {
        await guardHiveOpen(path, name);
        _usage[name] =
            await _inspect(path, name, legacyMetadata: legacyMetadata);
      } on FormatException catch (error) {
        if (_isInboxProjection(name)) {
          throw HistoryProjectionRejected(error.message);
        }
        rethrow;
      }
    }
    databaseRecovery?.checkAccess();
    final box = await Hive.openLazyBox<dynamic>(name,
        crashRecovery: false, compactionStrategy: (_, __) => false);
    return directory == null ? box : guardHiveBox(box);
  }

  Future<HistoryFileUsage> _inspect(String path, String name,
      {required bool legacyMetadata}) {
    if (_isInboxProjection(name)) {
      return validateHistoryFile(path, name,
          fileBytes: _inboxBytes,
          maxFrames: _inboxFrames,
          checkChecksum: true,
          measureLiveBytes: true);
    }
    // Existing eager metadata boxes may contain larger values.
    return legacyMetadata
        ? validateHistoryFile(path, name,
            recordBytes: 40 * 1024 * 1024, maxValues: 2000000)
        : validateHistoryFile(path, name);
  }

  HistoryCache scope(
    String name, {
    required bool Function() isCurrent,
    Box<dynamic>? invalidations,
    bool legacyMetadata = false,
  }) {
    bool current() => databaseRecovery?.requested != true && isCurrent();
    final maintainInbox = directory != null && _isInboxProjection(name);
    var painted = false;
    return HistoryCache(() => openLogical(name, legacyMetadata: legacyMetadata),
        isCurrent: current,
        invalidations: invalidations,
        runWrite: runExclusive<void>,
        onClear: () => _usage.remove(name),
        onInboxPaint: maintainInbox
            ? () {
                painted = true;
                return _queueInboxCompaction(name, current);
              }
            : null,
        reserveWrite: (bytes, frames, deleting) async {
          await _reserveWrite(name, bytes, frames, deleting,
              isCurrent: current, legacyMetadata: legacyMetadata);
          if (painted) unawaited(_queueInboxCompaction(name, current));
        });
  }

  /// Recheck disk usage after a successful restore or rollback.
  void invalidateWriteBudgets() {
    _usage.clear();
    _nextInboxScanAt.clear();
  }

  Future<void> _reserveWrite(String name, int bytes, int frames, bool deleting,
      {required bool Function() isCurrent,
      required bool legacyMetadata}) async {
    final path = directory;
    if (path == null) return;
    final inbox = _isInboxProjection(name);
    var current = _usage[name] ??
        await _inspect(path, name, legacyMetadata: legacyMetadata);
    // Keep headroom for tombstones even after ordinary cache writes stop.
    final byteLimit =
        (inbox ? _inboxBytes : historyFileBytes) - (deleting ? 0 : 256 * 1024);
    final frameLimit =
        (inbox ? _inboxFrames : historyFrameLimit) - (deleting ? 0 : 1024);
    bool wouldExceedBudget() =>
        current.bytes + bytes > byteLimit ||
        current.frames + frames > frameLimit;
    if (!isCurrent()) return;
    if (inbox && wouldExceedBudget() && Hive.isBoxOpen(name)) {
      // Before the first paint only the hard cap can force reclamation.
      current = await _compactInbox(path, name, isCurrent, requiredHeadroom: (
            bytes: byteLimit - bytes,
            frames: frameLimit - frames
          )) ??
          current;
    }
    if (!isCurrent()) return;
    if (wouldExceedBudget()) {
      rejectDatabaseGrowth(DatabaseCapacityFailure(
          name, DatabaseCapacityReason.activeAppendWouldExceedLimit,
          active: current.bytes,
          projected: current.bytes + bytes,
          live: current.liveBytes,
          limit: byteLimit));
    }
    // Reserve conservatively before append so partial I/O cannot undercount.
    _usage[name] = (
      bytes: current.bytes + bytes,
      frames: current.frames + frames,
      liveBytes: null,
    );
  }

  Future<void> _queueInboxCompaction(String name, bool Function() isCurrent) {
    final path = directory;
    if (path == null ||
        !isCurrent() ||
        !Hive.isBoxOpen(name) ||
        (_usage[name]?.bytes ?? 0) <
            (_nextInboxScanAt[name] ?? _inboxCompactAt)) {
      return Future<void>.value();
    }
    return _inboxCompactions.putIfAbsent(
        name,
        () => runExclusive(() async {
              try {
                await _compactInbox(path, name, isCurrent);
              } catch (_) {
                // Routine maintenance must never make the cache unavailable.
                _nextInboxScanAt[name] =
                    (_usage[name]?.bytes ?? _inboxCompactAt) +
                        _inboxRescanBytes;
                debugPrint('WebexLite deferred inbox journal compaction');
              } finally {
                _inboxCompactions.remove(name);
              }
            }));
  }

  Future<HistoryFileUsage?> _compactInbox(
      String path, String name, bool Function() isCurrent,
      {({int bytes, int frames})? requiredHeadroom}) async {
    if (!isCurrent() || !Hive.isBoxOpen(name)) return null;
    final box = await _opened[name];
    if (!isCurrent() || box == null || !box.isOpen) return null;
    await box.flush();
    if (!isCurrent() || !box.isOpen) return null;
    var measured = await _inspect(path, name, legacyMetadata: false);
    if (!isCurrent() || !box.isOpen) return null;
    final liveBytes = measured.liveBytes ?? measured.bytes;
    final reclaimed = measured.bytes - liveBytes;
    final shouldCompact = requiredHeadroom == null
        ? measured.bytes >= _inboxCompactAt && reclaimed * 3 >= measured.bytes
        : (measured.bytes > requiredHeadroom.bytes ||
                measured.frames > requiredHeadroom.frames) &&
            liveBytes <= requiredHeadroom.bytes &&
            box.length <= requiredHeadroom.frames;
    if (reclaimed > 0 && shouldCompact) {
      await reserveAndroidStorage(liveBytes, () async {
        if (!isCurrent() || !box.isOpen) return;
        await box.compact();
        await box.flush();
      });
      measured = await _inspect(path, name, legacyMetadata: false);
    }
    if (isCurrent() && box.isOpen) {
      _usage[name] = measured;
      _nextInboxScanAt[name] =
          math.max(_inboxCompactAt, measured.bytes + _inboxRescanBytes);
    }
    return measured;
  }
}

Iterable<String> _downloadedMessageKeys(List<dynamic> messageKeys) sync* {
  const head = 'message-head-v1:';
  const page = 'message-page-v1:';
  const legacySuffixes = ['_history_before', '_has_more', '_cached_at'];
  final keys = messageKeys.whereType<String>().toSet();
  final knownRooms = <String>{};
  for (final key in keys) {
    if (key.startsWith(head)) {
      knownRooms.add(key.substring(head.length));
      yield key;
    } else if (key.startsWith(page)) {
      yield key;
    } else {
      for (final suffix in legacySuffixes) {
        if (key.endsWith(suffix)) {
          knownRooms.add(key.substring(0, key.length - suffix.length));
          yield key;
          break;
        }
      }
    }
  }
  for (final key in keys) {
    if (knownRooms.contains(key) || _isWebexRoomId(key)) yield key;
  }
}

bool _isWebexRoomId(String key) {
  try {
    final decoded = utf8.decode(base64Url.decode(base64Url.normalize(key)));
    return RegExp(r'^ciscospark://[^/]+/ROOM/[^/]+$').hasMatch(decoded);
  } on FormatException {
    return false;
  }
}

/// A disposable presentation cache. Durability and full history stay in Hive.
class HistoryCache {
  HistoryCache(
    this._open, {
    required bool Function() isCurrent,
    Future<void> Function(Future<void> Function())? runWrite,
    Future<void> Function(int bytes, int frames, bool deleting)? reserveWrite,
    Box<dynamic>? invalidations,
    void Function()? onClear,
    Future<void> Function()? onInboxPaint,
  })  : _onClear = onClear,
        _isCurrent = isCurrent,
        _runWrite = runWrite ?? _writeDirectly,
        _reserveWrite = reserveWrite,
        _onInboxPaint = onInboxPaint,
        _invalidations = invalidations;

  static const _itemLimit = 100;
  static const _byteLimit = 512 * 1024;
  static const _writeLimit = historyRecordBytes;
  static const _invalidationsKey = 'deferred_message_history_invalidations';
  static const _invalidationLimit = 128;
  static Future<void> _writeDirectly(Future<void> Function() write) => write();

  final Future<BoxBase<dynamic>?> Function() _open;
  final bool Function() _isCurrent;
  final Future<void> Function(Future<void> Function()) _runWrite;
  final Future<void> Function(int bytes, int frames, bool deleting)?
      _reserveWrite;
  final Box<dynamic>? _invalidations;
  final void Function()? _onClear;
  final Future<void> Function()? _onInboxPaint;
  final _pendingInvalidations = <String>{};
  bool _invalidateAll = false;
  final _hot = <String, _CachedHistory>{};
  int _items = 0;
  int _bytes = 0;
  int _revision = 0;
  final _reads = <(String, int), Future<dynamic>>{};

  Future<dynamic> read(String key) async {
    if (!_isCurrent() || _isInvalidated(key)) return null;
    final hit = _hot.remove(key);
    if (hit != null) {
      _hot[key] = hit;
      return hit.value;
    }
    final request = (key, _revision);
    final pending = _reads[request] ??= _read(key, request.$2);
    try {
      final value = await pending;
      if (!_isCurrent() || _isInvalidated(key)) return null;
      // A concurrent edit or deletion superseded the joined read.
      return request.$2 == _revision ? value : read(key);
    } finally {
      if (identical(_reads[request], pending)) _reads.remove(request);
    }
  }

  Future<dynamic> _read(String key, int revision) async {
    final box = await _open();
    if (!_isCurrent() || box == null) return null;
    final value = await readBoxValue(box, key);
    if (!_isCurrent() || _isInvalidated(key) || _revision != revision) {
      return null;
    }
    if (value is List && value.length <= _itemLimit) {
      final bytes = _estimate(value, _byteLimit, 0);
      if (bytes <= _byteLimit) {
        _forget(key);
        while (_hot.isNotEmpty &&
            (_bytes + bytes > _byteLimit ||
                _items + value.length > _itemLimit)) {
          _forget(_hot.keys.first);
        }
        if (value.isNotEmpty) {
          _hot[key] = _CachedHistory(value, bytes);
          _items += value.length;
          _bytes += bytes;
        }
      }
    }
    return value;
  }

  /// A rejected download is a cache miss. Keep [read] strict for durable data
  /// and backup verification. A failed read does not change the stored record.
  Future<dynamic> readRebuildable(String key) async {
    try {
      return await read(key);
    } on FormatException {
      return null;
    }
  }

  Future<bool> containsKey(String key) async {
    if (!_isCurrent()) return false;
    final box = await _open();
    if (!_isCurrent()) return false;
    final found = box is SegmentedHistoryBox
        ? await box.exists(key)
        : box?.containsKey(key) == true;
    return _isCurrent() && found;
  }

  Future<void> flush() => _runWrite(() async {
        if (!_isCurrent()) return;
        final box = await _open();
        if (_isCurrent()) await box?.flush();
      });

  /// Enables background maintenance without opening a hidden or unavailable box.
  Future<void> afterInboxPaint() => _isCurrent()
      ? _onInboxPaint?.call() ?? Future<void>.value()
      : Future<void>.value();

  void _forget(String key) {
    final removed = _hot.remove(key);
    if (removed == null) return;
    _items -= removed.value.length;
    _bytes -= removed.bytes;
  }

  /// Preserves the stored history/cursor pair when a new combined snapshot
  /// exceeds the budget. Serialize items incrementally to bound the temporary
  /// copies even while a conversation has many pages loaded in the UI.
  Future<void> putRows<T>(
      String key,
      Iterable<T> rows,
      Map<String, dynamic> Function(T row) serialize,
      Map<String, dynamic> metadata,
      {bool Function()? isCurrent}) async {
    var remaining = _writeLimit - _estimate(metadata, _writeLimit, 0) - 4096;
    final projected = <Map<String, dynamic>>[];
    for (final row in rows) {
      final value = serialize(row);
      remaining -= _estimate(value, remaining, 0);
      if (remaining < 0) return;
      projected.add(value);
    }
    await putAll({key: projected, ...metadata}, isCurrent: isCurrent);
  }

  Future<void> putAll(Map<String, dynamic> entries,
          {bool Function()? isCurrent}) =>
      _runWrite(() async {
        bool current() => _isCurrent() && (isCurrent?.call() ?? true);
        if (!current()) return;
        final box = await _open();
        if (!current() || box == null) return;
        final bytes = _estimate(entries, _writeLimit, 0);
        if (bytes > _writeLimit) {
          throw const FormatException(
              'History exceeds the cache write budget.');
        }
        if (box is! SegmentedHistoryBox) {
          await _reserveWrite?.call(bytes, entries.length, false);
        }
        if (!current()) return;
        _invalidate(entries.keys);
        try {
          if (box is SegmentedHistoryBox) {
            await box.publish(entries, isCurrent: current);
          } else {
            await box.putAll(entries);
          }
          if (!current()) return;
          if (entries.keys.any(_isInvalidated)) {
            await box.flush();
            await _clearInvalidations(entries.keys);
          }
        } finally {
          _invalidate(entries.keys);
        }
      });

  Future<void> delete(String key, {bool Function()? isCurrent}) {
    bool current() => _isCurrent() && (isCurrent?.call() ?? true);
    if (!current()) return Future<void>.value();
    if (_invalidations != null) {
      _pendingInvalidations.add(key);
      if (_pendingInvalidations.length > _invalidationLimit) {
        _invalidateAll = true;
        _pendingInvalidations.clear();
      }
    }
    _invalidate([key]);
    return _runWrite(() async {
      if (!current()) return;
      try {
        try {
          await _saveInvalidation(key);
        } catch (_) {
          // Try the physical deletion even if the preference write failed.
        }
        final box = await _open();
        if (!current() || box == null) return;
        if (box is SegmentedHistoryBox) {
          await box.mask([key], isCurrent: current);
        } else if (box.containsKey(key)) {
          await _reserveWrite?.call(64 + 3 * key.length, 1, true);
          if (!current()) return;
          await box.delete(key);
          await box.flush();
        }
        if (current()) await _clearInvalidations([key]);
      } finally {
        _invalidate([key]);
      }
    });
  }

  /// Prune only summaries excluded from the newly committed durable order.
  Future<void> pruneDerivedKeys(String prefix, Set<String> retained,
          {required bool Function() isCurrent}) =>
      _runWrite(() async {
        bool current() => _isCurrent() && isCurrent();
        if (!current()) return;
        final box = await _open();
        if (!current() || box == null) return;
        final obsolete = box.keys
            .whereType<String>()
            .where((key) => key.startsWith(prefix) && !retained.contains(key))
            .toList(growable: false);
        const batchLimit = 128;
        for (var i = 0; i < obsolete.length; i += batchLimit) {
          final batch =
              obsolete.skip(i).take(batchLimit).toList(growable: false);
          final bytes =
              batch.fold(0, (total, key) => total + 64 + 3 * key.length);
          await _reserveWrite?.call(bytes, batch.length, true);
          if (!current()) return;
          _invalidate(batch);
          try {
            await box.deleteAll(batch);
            await box.flush();
          } finally {
            _invalidate(batch);
          }
        }
      });

  bool _isInvalidated(String key) {
    if (_invalidateAll || _pendingInvalidations.contains(key)) return true;
    final prefs = _invalidations;
    if (prefs == null || !prefs.isOpen) return false;
    final saved = prefs.get(_invalidationsKey);
    return saved == true || (saved is List && saved.contains(key));
  }

  Future<void> _saveInvalidation(String key) async {
    final prefs = _invalidations;
    if (prefs == null || !prefs.isOpen) return;
    final saved = prefs.get(_invalidationsKey);
    if (saved == true) return;
    if (saved is List && saved.length > _invalidationLimit) {
      await prefs.put(_invalidationsKey, true);
      await prefs.flush();
      return;
    }
    final keys = <String>{
      if (saved is List) ...saved.whereType<String>(),
      key,
    };
    await prefs.put(_invalidationsKey,
        keys.length > _invalidationLimit ? true : keys.toList());
    await prefs.flush();
  }

  Future<void> _clearInvalidations(Iterable<String> keys) async {
    final prefs = _invalidations;
    if (prefs == null || !prefs.isOpen || _invalidateAll) return;
    final saved = prefs.get(_invalidationsKey);
    if (saved == true) return;
    if (saved is List) {
      final remaining = saved.whereType<String>().toSet()..removeAll(keys);
      if (remaining.length != saved.length) {
        if (remaining.isEmpty) {
          await prefs.delete(_invalidationsKey);
        } else {
          await prefs.put(_invalidationsKey, remaining.toList());
        }
        await prefs.flush();
      }
    }
    _pendingInvalidations.removeAll(keys);
  }

  void _invalidate(Iterable<String> keys) {
    ++_revision;
    for (final key in keys) {
      _forget(key);
    }
  }

  Future<List<String>> keys(bool Function(String) include,
      {bool includeLegacy = true}) async {
    if (!_isCurrent()) return const [];
    final box = await _open();
    if (!_isCurrent() || box == null) return const [];
    final keys = box is SegmentedHistoryBox
        ? await box.logicalKeys(includeLegacy: includeLegacy)
        : box.keys;
    if (!_isCurrent()) return const [];
    return keys.whereType<String>().where(include).toList(growable: false);
  }

  /// Explicit scans visit indexed records before opening the legacy journal.
  Stream<String> keyStream(bool Function(String) include) async* {
    if (!_isCurrent()) return;
    final box = await _open();
    if (!_isCurrent() || box == null) return;
    if (box is SegmentedHistoryBox) {
      final native = (await box.logicalKeys(includeLegacy: false)).toSet();
      for (final key in native.whereType<String>().where(include)) {
        if (!_isCurrent()) return;
        yield key;
      }
      if (!_isCurrent()) return;
      final all = await box.logicalKeys();
      for (final key in all.whereType<String>().where(include)) {
        if (!_isCurrent()) return;
        if (!native.contains(key)) yield key;
      }
    } else {
      for (final key in box.keys.whereType<String>().where(include)) {
        if (!_isCurrent()) return;
        yield key;
      }
    }
  }

  Future<void> clear() => _runWrite(() async {
        if (!_isCurrent()) return;
        final box = await _open();
        if (!_isCurrent() || box == null) return;
        _invalidate(_hot.keys.toList());
        try {
          if (box is SegmentedHistoryBox) {
            await box.publish(const {}, replace: true, isCurrent: _isCurrent);
          } else {
            await box.clear();
          }
        } finally {
          _onClear?.call();
          _invalidate(_hot.keys.toList());
        }
      });

  /// Iterates existing values for offline search, one record at a time.
  Stream<dynamic> values(
      {int? limit = 20, bool Function(String)? include}) async* {
    final keys = keyStream(include ??
        (key) =>
            !key.endsWith('_cached_at') &&
            !key.endsWith('_history_before') &&
            !key.endsWith('_has_more'));
    await for (final key in limit == null ? keys : keys.take(limit)) {
      if (!_isCurrent()) return;
      if (_isInvalidated(key)) continue;
      final value = await read(key);
      if (_isCurrent() && !_isInvalidated(key)) yield value;
    }
  }

  static int _estimate(dynamic value, int remaining, int depth) {
    if (depth > 32 || remaining < 64) return remaining + 1;
    if (value is String) return 64 + 3 * value.length;
    if (value is Uint8List) return 64 + value.length;
    int used = 64;
    if (value is Map) {
      for (final entry in value.entries) {
        used += _estimate(entry.key, remaining - used, depth + 1);
        if (used > remaining) return used;
        used += _estimate(entry.value, remaining - used, depth + 1);
        if (used > remaining) return used;
      }
    } else if (value is Iterable) {
      for (final item in value) {
        used += _estimate(item, remaining - used, depth + 1);
        if (used > remaining) return used;
      }
    }
    return used;
  }
}

class _CachedHistory {
  _CachedHistory(this.value, this.bytes);
  final List<dynamic> value;
  final int bytes;
}

Future<dynamic> readBoxValue(BoxBase<dynamic> box, dynamic key) async {
  if (box is Box<dynamic>) return box.get(key);
  return (box as LazyBox<dynamic>).get(key);
}

/// Bounds the additional decoded data assembled for one explicit export or
/// preflight. Legacy eager boxes have already paid their decode cost.
class HistorySnapshotBudget {
  static void checkWritable(Map<dynamic, dynamic> values) {
    if (values.length > historyFrameLimit - 1024) {
      throw const FormatException('Backup exceeds the history write budget.');
    }
    int bytes = 0;
    for (final entry in values.entries) {
      final frame = HistoryCache._estimate(entry.key, historyRecordBytes, 0) +
          HistoryCache._estimate(entry.value, historyRecordBytes, 0);
      bytes += frame;
      if (frame > historyRecordBytes || bytes > historyFileBytes - 256 * 1024) {
        throw const FormatException('Backup exceeds the history write budget.');
      }
    }
  }

  static Future<void> putAll(
      BoxBase<dynamic> box, Map<dynamic, dynamic> values) async {
    if (box is Box<dynamic>) {
      await box.putAll(values);
      return;
    }
    final batch = <dynamic, dynamic>{};
    var bytes = 0;
    for (final entry in values.entries) {
      final length = HistoryCache._estimate(entry.key, historyRecordBytes, 0) +
          HistoryCache._estimate(entry.value, historyRecordBytes, 0);
      if (bytes + length > historyRecordBytes && batch.isNotEmpty) {
        await box.putAll(batch);
        batch.clear();
        bytes = 0;
      }
      batch[entry.key] = entry.value;
      bytes += length;
    }
    if (batch.isNotEmpty) await box.putAll(batch);
  }

  int _remaining = 32 * 1024 * 1024;

  Future<Map<dynamic, dynamic>> read(BoxBase<dynamic> box) async {
    if (box is Box<dynamic>) return box.toMap();
    final values = <dynamic, dynamic>{};
    final keys = box is SegmentedHistoryBox
        ? await box.logicalKeys()
        : box.keys.toList(growable: false);
    for (final key in keys) {
      final value = await readBoxValue(box, key);
      _remaining -= HistoryCache._estimate(key, _remaining, 0);
      _remaining -= HistoryCache._estimate(value, _remaining, 0);
      if (_remaining < 0) {
        throw const FormatException('Backup exceeds the history read budget.');
      }
      values[key] = value;
    }
    return values;
  }
}
