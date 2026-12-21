import 'dart:typed_data';

import 'package:hive_ce/hive.dart';

import 'history_storage_limits.dart';

import 'history_storage_guard_stub.dart'
    if (dart.library.io) 'history_storage_guard_native.dart';

/// Opens the original Hive history boxes only on demand. Registration is
/// shared across UI scopes and explicit backup operations.
class HistoryStorage {
  HistoryStorage(this.directory);

  final String? directory;
  final _opened = <String, Future<BoxBase<dynamic>>>{};
  final _usage = <String, HistoryFileUsage>{};
  Future<void> _pendingWrites = Future<void>.value();

  Future<T> runExclusive<T>(Future<T> Function() action) {
    final result = _pendingWrites.then((_) => action());
    _pendingWrites =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<BoxBase<dynamic>> open(String name) {
    final existing = _opened[name];
    if (existing != null) return existing;
    // Keep the failed future as well. Hive may still be closing the backend
    // asynchronously after initialization fails.
    return _opened[name] = _open(name);
  }

  Future<BoxBase<dynamic>> _open(String name) async {
    if (Hive.isBoxOpen(name)) {
      try {
        return Hive.box<dynamic>(name);
      } on HiveError {
        return Hive.lazyBox<dynamic>(name);
      }
    }
    if (directory case final String path) {
      _usage[name] = await validateHistoryFile(path, name);
    }
    return Hive.openLazyBox<dynamic>(name,
        crashRecovery: false, compactionStrategy: (_, __) => false);
  }

  HistoryCache scope(
    String name, {
    required bool Function() isCurrent,
    Box<dynamic>? invalidations,
  }) =>
      HistoryCache(() => open(name),
          isCurrent: isCurrent,
          invalidations: invalidations,
          runWrite: runExclusive<void>,
          reserveWrite: (bytes, frames, deleting) =>
              _reserveWrite(name, bytes, frames, deleting));

  /// Recheck disk usage after a successful restore or rollback.
  void invalidateWriteBudgets() => _usage.clear();

  Future<void> _reserveWrite(
      String name, int bytes, int frames, bool deleting) async {
    final path = directory;
    if (path == null) return;
    final current = _usage[name] ?? await validateHistoryFile(path, name);
    final projected =
        (bytes: current.bytes + bytes, frames: current.frames + frames);
    // Keep headroom for tombstones even after ordinary cache writes stop.
    final byteLimit = historyFileBytes - (deleting ? 0 : 256 * 1024);
    final frameLimit = historyFrameLimit - (deleting ? 0 : 1024);
    if (projected.bytes > byteLimit || projected.frames > frameLimit) {
      throw const FormatException('History store exceeds the write budget.');
    }
    // Reserve conservatively before append so partial I/O cannot undercount.
    _usage[name] = projected;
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
  })  : _isCurrent = isCurrent,
        _runWrite = runWrite ?? _writeDirectly,
        _reserveWrite = reserveWrite,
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
  final _pendingInvalidations = <String>{};
  bool _invalidateAll = false;
  final _hot = <String, _CachedHistory>{};
  int _items = 0;
  int _bytes = 0;
  int _revision = 0;

  Future<dynamic> read(String key) async {
    if (!_isCurrent() || _isInvalidated(key)) return null;
    final hit = _hot.remove(key);
    if (hit != null) {
      _hot[key] = hit;
      return hit.value;
    }
    final revision = _revision;
    final box = await _open();
    if (!_isCurrent() || box == null) return null;
    final value = await readBoxValue(box, key);
    if (!_isCurrent() || _isInvalidated(key)) return null;
    if (_revision != revision) {
      // A concurrent edit or deletion invalidated this read. Retry from disk.
      return read(key);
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

  Future<bool> containsKey(String key) async {
    if (!_isCurrent()) return false;
    final box = await _open();
    return _isCurrent() && box?.containsKey(key) == true;
  }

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
      Map<String, dynamic> metadata) async {
    var remaining = _writeLimit - _estimate(metadata, _writeLimit, 0) - 4096;
    final projected = <Map<String, dynamic>>[];
    for (final row in rows) {
      final value = serialize(row);
      remaining -= _estimate(value, remaining, 0);
      if (remaining < 0) return;
      projected.add(value);
    }
    await putAll({key: projected, ...metadata});
  }

  Future<void> putAll(Map<String, dynamic> entries) => _runWrite(() async {
        if (!_isCurrent()) return;
        final box = await _open();
        if (!_isCurrent() || box == null) return;
        final bytes = _estimate(entries, _writeLimit, 0);
        if (bytes > _writeLimit) {
          throw const FormatException(
              'History exceeds the cache write budget.');
        }
        await _reserveWrite?.call(bytes, entries.length, false);
        if (!_isCurrent()) return;
        _invalidate(entries.keys);
        try {
          await box.putAll(entries);
          if (entries.keys.any(_isInvalidated)) {
            await box.flush();
            await _clearInvalidations(entries.keys);
          }
        } finally {
          _invalidate(entries.keys);
        }
      });

  Future<void> delete(String key) {
    if (!_isCurrent()) return Future<void>.value();
    if (_invalidations != null) {
      _pendingInvalidations.add(key);
      if (_pendingInvalidations.length > _invalidationLimit) {
        _invalidateAll = true;
        _pendingInvalidations.clear();
      }
    }
    _invalidate([key]);
    return _runWrite(() async {
      if (!_isCurrent()) return;
      try {
        try {
          await _saveInvalidation(key);
        } catch (_) {
          // Try the physical deletion even if the preference write failed.
        }
        final box = await _open();
        if (!_isCurrent() || box == null) return;
        if (box.containsKey(key)) {
          await _reserveWrite?.call(64 + 3 * key.length, 1, true);
          if (!_isCurrent()) return;
          await box.delete(key);
          await box.flush();
        }
        await _clearInvalidations([key]);
      } finally {
        _invalidate([key]);
      }
    });
  }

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

  /// Iterates existing room values for offline search, one record at a time.
  Stream<dynamic> values() async* {
    if (!_isCurrent()) return;
    final box = await _open();
    if (!_isCurrent() || box == null) return;
    final keys = box.keys
        .whereType<String>()
        .where((key) =>
            !key.endsWith('_cached_at') &&
            !key.endsWith('_history_before') &&
            !key.endsWith('_has_more'))
        .take(20)
        .toList(growable: false);
    for (final key in keys) {
      if (!_isCurrent()) return;
      if (_isInvalidated(key)) continue;
      final value = await readBoxValue(box, key);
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
    for (final key in box.keys.toList(growable: false)) {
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
