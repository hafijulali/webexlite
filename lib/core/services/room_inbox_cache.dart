import 'dart:convert';

import 'package:cryptography/dart.dart';
import 'package:webexapis/routes/rooms/model.dart';

import 'history_storage.dart';

class InboxRoomReference {
  const InboxRoomReference(this.id, this.lastActivity, {required this.indexed});

  InboxRoomReference.fresh(Room room)
      : this(room.id, room.lastActivity, indexed: true);

  final String id;
  final String? lastActivity;
  final bool indexed;
}

class RoomInboxIndex {
  const RoomInboxIndex(this.order, this.cursor, {this.fetchedAt});

  final List<InboxRoomReference> order;
  final String? cursor;
  final int? fetchedAt;
}

/// The projection contains order/cursor and independently readable summaries.
/// Full rows share the existing account's rooms store with its legacy snapshot.
class RoomInboxCache {
  RoomInboxCache(this._projection, this._cold);

  static const indexKey = 'inbox.v1.index';
  static const _coldIndexKey = 'inbox.v1.cold-index';
  static const legacyRoomsKey = 'rooms';
  static const fullRoomPrefix = 'inbox.v1.room:';
  static const _summaryPrefix = 'inbox.v1.summary:';
  static const _limit = 4096;
  static const _indexBytes = 512 * 1024;

  static final _publications = Expando<Future<void>>();

  final HistoryCache _projection;
  final HistoryCache _cold;

  static String _digest(String id) =>
      base64UrlEncode(const DartSha256().hashSync(utf8.encode(id)).bytes);
  static String fullRoomKey(String id) => '$fullRoomPrefix${_digest(id)}';
  static String _summaryKey(String id) => '$_summaryPrefix${_digest(id)}';

  Future<RoomInboxIndex?> readIndex() async =>
      _decodeIndex(await _projection.read(indexKey), useSummaries: true);

  Future<RoomInboxIndex?> readColdIndex() async =>
      _decodeIndex(await _cold.readRebuildable(_coldIndexKey),
          useSummaries: false);

  RoomInboxIndex? _decodeIndex(dynamic raw, {required bool useSummaries}) {
    if (raw is! Map || raw['version'] != 1) return null;
    final rows = raw['order'];
    final cursor = raw['cursor'];
    if (rows is! List ||
        rows.length > _limit ||
        (cursor != null && cursor is! String)) {
      return null;
    }
    final order = <InboxRoomReference>[];
    final seen = <String>{};
    for (final row in rows) {
      if (row is! List ||
          row.length != 3 ||
          row[0] is! String ||
          row[2] is! bool ||
          (row[1] != null && row[1] is! String) ||
          !seen.add(row[0] as String)) {
        return null;
      }
      order.add(InboxRoomReference(row[0] as String, row[1] as String?,
          indexed: useSummaries && (row[2] as bool)));
    }
    final fetchedAt = raw['fetchedAt'];
    return RoomInboxIndex(order, cursor as String?,
        fetchedAt: fetchedAt is int ? fetchedAt : null);
  }

  Future<Room?> readSummary(String id) async {
    final raw = await _projection.readRebuildable(_summaryKey(id));
    if (raw is Map && raw['id'] == id) {
      try {
        return Room.fromJson({
          ...raw.cast<String, dynamic>(),
          'creatorId': '',
          'created': '',
        });
      } catch (_) {/* Allow a cold fallback for an incomplete summary. */}
    }
    return readFull(id);
  }

  Future<Room?> readFull(String id) async {
    final raw = await _cold.readRebuildable(fullRoomKey(id));
    if (raw is! Map || raw['id'] != id) return null;
    try {
      return Room.fromJson(raw.cast<String, dynamic>());
    } catch (_) {
      return null;
    }
  }

  Future<dynamic> readLegacyRows() => _cold.read(legacyRoomsKey);
  Future<dynamic> readLegacyCursor() => _cold.read('rooms_next_link');
  Future<dynamic> readLegacyFetchedAt() => _cold.read('rooms_cached_at');

  Future<void> persist({
    required Iterable<InboxRoomReference> order,
    required Iterable<Room> rooms,
    required String? cursor,
    int? fetchedAt,
    bool Function()? isCurrent,
  }) async {
    final pending = (_publications[_cold] ?? Future<void>.value()).then((_) =>
        _persist(order, rooms, cursor, fetchedAt, isCurrent ?? () => true));
    final tail =
        pending.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _publications[_cold] = tail;
    try {
      await pending;
    } finally {
      if (identical(_publications[_cold], tail)) _publications[_cold] = null;
    }
  }

  Future<void> _persist(
    Iterable<InboxRoomReference> order,
    Iterable<Room> rooms,
    String? cursor,
    int? fetchedAt,
    bool Function() isCurrent,
  ) async {
    if (!isCurrent()) return;
    final ordered = order.take(_limit + 1).toList(growable: false);
    if (ordered.length > _limit) return;
    Map<String, dynamic> encodeIndex(Set<String> summaries) => {
          'version': 1,
          'order': [
            for (final row in ordered)
              [row.id, row.lastActivity, summaries.contains(row.id)],
          ],
          'cursor': cursor,
          if (fetchedAt != null) 'fetchedAt': fetchedAt,
        };
    final coldIndex = encodeIndex(const {});
    if (utf8.encode(jsonEncode(coldIndex)).length > _indexBytes) return;
    final fetched = rooms.toList(growable: false);
    final summaries = {for (final room in fetched) room.id};
    // Flush removal of the old projection pointer before changing durable
    // data. If any later write fails, the cold index remains discoverable.
    var projectionUsable = true;
    try {
      if (await _projection.containsKey(indexKey)) {
        final previous = await readIndex();
        // Trust only the last published hot index and this batch, since a
        // failed summary write can leave an older value for the same room.
        if (previous != null) {
          summaries.addAll(
              previous.order.where((row) => row.indexed).map((row) => row.id));
        }
      }
      await _projection.delete(indexKey, isCurrent: isCurrent);
    } on HistoryProjectionRejected {
      // Native preflight rejects this untouched file on every reopen, so it
      // cannot mask the cold index. Preserve it and keep refreshing cold data.
      projectionUsable = false;
    }
    if (!isCurrent()) return;
    if (fetched.isNotEmpty) {
      await _cold.putAll({
        for (final room in fetched) fullRoomKey(room.id): room.toJson(),
      }, isCurrent: isCurrent);
      await _cold.flush();
    }
    await _cold.putAll({_coldIndexKey: coldIndex}, isCurrent: isCurrent);
    await _cold.flush();
    if (!isCurrent() || !projectionUsable) return;
    await _projection.pruneDerivedKeys(
        _summaryPrefix,
        {
          for (final row in ordered)
            if (summaries.contains(row.id)) _summaryKey(row.id)
        },
        isCurrent: isCurrent);
    if (fetched.isNotEmpty) {
      await _projection.putAll({
        for (final room in fetched)
          _summaryKey(room.id): {
            'id': room.id,
            'title': room.title,
            'type': room.type,
            'description': room.description,
          }
      }, isCurrent: isCurrent);
      await _projection.flush();
    }
    await _projection
        .putAll({indexKey: encodeIndex(summaries)}, isCurrent: isCurrent);
    await _projection.flush();
  }
}
