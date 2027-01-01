import 'dart:convert';

import 'package:cryptography/dart.dart';
import 'package:uuid/uuid.dart';

import 'history_storage.dart';

/// The account's existing messages box owns both formats. Page keys are
/// opaque and never double as REST cursors.
class MessageHistoryPages {
  const MessageHistoryPages(this.cache);

  final HistoryCache? cache;
  static const pageSize = 50;
  static const _headPrefix = 'message-head-v1:';
  static const _pagePrefix = 'message-page-v1:';

  static String headKey(String roomId) => '$_headPrefix$roomId';
  static String newPageKey() => '$_pagePrefix${const Uuid().v4()}';

  Future<MessageHistoryPage?> readPage(String key) async {
    final value = await cache?.readRebuildable(key);
    if (value is! Map || value['rows'] is! List) return null;
    final rows = value['rows'] as List;
    if (rows.length > pageSize || value['next'] is! String) return null;
    final next = value['next'] as String;
    if (!next.startsWith(_pagePrefix) || next == key) return null;
    final before = value['before'];
    final requestedBefore = value['requestedBefore'];
    if ((before != null && before is! String) ||
        (requestedBefore != null && requestedBefore is! String)) {
      return null;
    }
    return MessageHistoryPage(
      rows: rows,
      next: next,
      before: before as String?,
      requestedBefore: requestedBefore as String?,
      hasMore: value['hasMore'] == true,
      readNext: value['readNext'] == true,
    );
  }

  Future<List?> readLegacy(String roomId) async {
    // A corrupt or invalidated indexed head never revives the old snapshot.
    if (await cache?.containsKey(headKey(roomId)) == true) return null;
    final value = await cache?.read(roomId);
    return value is List ? value : null;
  }

  Future<bool> hasNext(MessageHistoryPage page) async =>
      page.readNext || await cache?.containsKey(page.next) == true;

  Future<String?> readLegacyBefore(String roomId) async =>
      await cache?.read('${roomId}_history_before') as String?;

  Future<bool?> readLegacyHasMore(String roomId) async =>
      await cache?.read('${roomId}_has_more') as bool?;

  Future<void> writePage(
      String key, MessageHistoryPage page, bool Function() current) async {
    await cache?.putAll({key: _encode(page)}, isCurrent: current);
  }

  /// A repacked page is immutable while older committed heads can still
  /// reference it. Refreshes with the same rows and successor reuse its key.
  Future<String> writePackedPage(
      String roomId, MessageHistoryPage page, bool Function() current) async {
    final value = _encode(page);
    final hash = const DartSha256().newHashSink();
    JsonUtf8Encoder().startChunkedConversion(hash)
      ..add([roomId, value])
      ..close();
    final key = '$_pagePrefix${base64UrlEncode(hash.hashSync().bytes)}';
    await cache?.putAll({key: value}, isCurrent: current);
    return key;
  }

  Map<String, dynamic> _encode(MessageHistoryPage page) {
    if (page.rows.length > pageSize) {
      throw const FormatException('Message history page is too large.');
    }
    return {
      'rows': page.rows,
      'next': page.next,
      'before': page.before,
      'requestedBefore': page.requestedBefore,
      'hasMore': page.hasMore,
      'readNext': page.readNext,
    };
  }

  Future<void> invalidate(String roomId) async {
    // The unindexed fallback must be invalidated before dropping the head.
    try {
      await cache?.delete(roomId);
    } finally {
      await cache?.delete(headKey(roomId));
      await cache?.delete('${roomId}_cached_at');
    }
  }

  /// Explicit global search visits only canonical data and has a page budget.
  /// Superseded continuations and old snapshots for indexed rooms stay cold.
  Stream<List> searchValues(
      {int? limit = 20, bool eagerLegacy = false}) async* {
    final store = cache;
    if (store == null) return;
    if (limit != null && limit <= 0) return;
    bool include(String key) =>
        !key.startsWith(_pagePrefix) &&
        !key.endsWith('_cached_at') &&
        !key.endsWith('_history_before') &&
        !key.endsWith('_has_more');

    // An already-open eager journal can check membership from its key set.
    // Native history defers the legacy journal until the key stream needs it.
    final eagerKeys =
        eagerLegacy ? (await store.keys((_) => true)).toSet() : null;
    final keys = eagerKeys == null
        ? store.keyStream(include)
        : Stream.fromIterable(eagerKeys.where(include));
    Future<bool> hasKey(String key) async =>
        eagerKeys?.contains(key) ?? await store.containsKey(key);
    final continuations = <({String key, bool expected})>[];
    final visited = <String>{};
    var read = 0;
    await for (final key in keys) {
      if (!key.startsWith(_headPrefix)) {
        // Test for an indexed head only when this fallback is demanded.
        if (await hasKey(headKey(key))) continue;
        ++read;
        final value = await store.read(key);
        if (value is List) yield value;
      } else {
        ++read;
        final page = await readPage(key);
        if (page != null) {
          yield page.rows;
          continuations.add((key: page.next, expected: page.readNext));
        }
      }
      // End before the key stream can open the legacy journal.
      if (limit != null && read >= limit) return;
    }
    // Give each room a chance to contribute its head before deep history from
    // a single conversation can exhaust the global cache search budget.
    for (var index = 0; index < continuations.length; index++) {
      if (limit != null && read >= limit) return;
      final candidate = continuations[index];
      if (!visited.add(candidate.key)) continue;
      if (!candidate.expected && !await hasKey(candidate.key)) {
        continue;
      }
      ++read;
      final page = await readPage(candidate.key);
      if (page == null) continue;
      yield page.rows;
      continuations.add((key: page.next, expected: page.readNext));
    }
  }
}

class MessageHistoryPage {
  const MessageHistoryPage({
    required this.rows,
    required this.next,
    required this.before,
    required this.hasMore,
    required this.readNext,
    this.requestedBefore,
  });

  final List rows;
  final String next;
  final String? before;
  final bool hasMore;
  final bool readNext;

  /// A detached cached segment can be shown across a gap. Its REST cursor can
  /// only advance pagination after the request frontier reaches this page.
  final String? requestedBefore;
}
