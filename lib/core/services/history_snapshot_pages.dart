import 'dart:async';

import 'package:flutter/widgets.dart';

import 'history_storage.dart';

class HistorySnapshotIndex {
  const HistorySnapshotIndex(this.keys, this.metadata, this.bank);

  final List<String> keys;
  final Map<dynamic, dynamic> metadata;
  final int bank;
}

/// A bounded manifest and separately readable pages in an existing history box.
class HistorySnapshotPages {
  const HistorySnapshotPages(this._cache, this.name);

  static const pageSize = 20;
  static const _maxPages = 512;
  final HistoryCache? _cache;
  final String name;
  static final _writes = Expando<Map<String, Future<void>>>();

  String get indexKey => '$name.index.v2';
  String get _pagePrefix => '$name.page.v2:';

  Future<HistorySnapshotIndex?> readIndex() async {
    final raw = await _cache?.read(indexKey);
    if (raw == null) return null;
    if (raw is! Map || raw['keys'] is! List || raw['metadata'] is! Map) {
      throw const FormatException('Invalid history index.');
    }
    final keys = raw['keys'] as List;
    final bank = raw['bank'];
    if (bank is! int || (bank != 0 && bank != 1) || keys.length > _maxPages) {
      throw const FormatException('Invalid history page order.');
    }
    for (var i = 0; i < keys.length; i++) {
      if (keys[i] != _pageKey(bank, i)) {
        throw const FormatException('Invalid history page order.');
      }
    }
    return HistorySnapshotIndex(
        keys.cast<String>(), raw['metadata'] as Map, bank);
  }

  Future<List<dynamic>?> readPage(
      HistorySnapshotIndex index, int offset) async {
    if (offset < 0 || offset >= index.keys.length) return null;
    final raw = await _cache?.read(index.keys[offset]);
    return raw is List && raw.length <= pageSize ? raw : null;
  }

  String _pageKey(int bank, int offset) => '$_pagePrefix$bank:$offset';

  Future<HistorySnapshotIndex> write(
      Iterable<Map<String, dynamic>> rows, Map<String, dynamic> metadata,
      {HistorySnapshotIndex? previous,
      required bool Function() isCurrent}) async {
    final cache = _cache;
    if (cache == null) return HistorySnapshotIndex(const [], metadata, 0);
    final writes = _writes[cache] ??= {};
    final next = (writes[name] ?? Future<void>.value())
        .then((_) => _write(cache, rows, metadata, previous, isCurrent));
    final tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    writes[name] = tail;
    try {
      return await next;
    } finally {
      if (identical(writes[name], tail)) writes.remove(name);
    }
  }

  Future<HistorySnapshotIndex> _write(
      HistoryCache cache,
      Iterable<Map<String, dynamic>> rows,
      Map<String, dynamic> metadata,
      HistorySnapshotIndex? previous,
      bool Function() isCurrent) async {
    final keys = [...?previous?.keys];
    int bank;
    if (previous != null) {
      bank = previous.bank;
    } else {
      // Replace into the inactive set of keys. A failed write leaves the
      // committed index and its pages intact; repeated refreshes reuse keys.
      final active = await _cache!.read(indexKey);
      bank = active is Map && active['bank'] == 0 ? 1 : 0;
    }
    final cursor = rows.iterator;
    var remaining = cursor.moveNext();
    while (remaining) {
      if (!isCurrent()) return HistorySnapshotIndex(keys, metadata, bank);
      if (keys.length >= _maxPages) {
        throw const FormatException('History page limit reached.');
      }
      final page = <Map<String, dynamic>>[];
      do {
        page.add(cursor.current);
        remaining = cursor.moveNext();
      } while (remaining && page.length < pageSize);
      final key = _pageKey(bank, keys.length);
      await cache.putAll({key: page}, isCurrent: isCurrent);
      keys.add(key);
    }
    await cache.flush();
    await cache.putAll({
      indexKey: {'bank': bank, 'keys': keys, 'metadata': metadata}
    }, isCurrent: isCurrent);
    await cache.flush();
    return HistorySnapshotIndex(keys, metadata, bank);
  }
}

Future<void> afterHistoryFrame() {
  final painted = Completer<void>();
  final binding = WidgetsBinding.instance;
  binding.addPostFrameCallback((_) => painted.complete());
  binding.ensureVisualUpdate();
  return painted.future;
}
