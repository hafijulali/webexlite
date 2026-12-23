import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team, standardSerializers;

import 'history_storage.dart';
import 'cache_strategy.dart';

/// A single complete collection. A missing or invalid record is a cache miss.
class TeamsCache {
  const TeamsCache(this.history, {this.cacheStrategy = CacheStrategy.long});
  final HistoryCache history;
  final CacheStrategy cacheStrategy;
  static const _key = 'teams.snapshot.v1';
  static const _headKey = 'teams.head.v1';
  static const firstPageSize = 20;

  bool isFresh(int fetchedAt, {required DateTime now}) =>
      cacheStrategy.isFresh(fetchedAt, now: now);

  Future<({List<Team> teams, int fetchedAt})?> read() async =>
      _decode(await history.readRebuildable(_key));

  Future<({List<Team> teams, int fetchedAt})?> readFirstPage() async {
    final head = await history.readRebuildable(_headKey);
    return _decode(head ?? await history.readRebuildable(_key),
        limit: firstPageSize);
  }

  static ({List<Team> teams, int fetchedAt})? _decode(dynamic value,
      {int? limit}) {
    if (value is! Map ||
        value['fetchedAt'] is! int ||
        value['items'] is! List) {
      return null;
    }
    try {
      final raw = value['items'] as List;
      final teams = (limit == null ? raw : raw.take(limit))
          .map((item) =>
              standardSerializers.deserializeWith(Team.serializer, item)!)
          .toList(growable: false);
      return (teams: teams, fetchedAt: value['fetchedAt'] as int);
    } catch (_) {
      return null;
    }
  }

  Future<void> write(List<Team> teams, {required bool Function() isCurrent}) {
    final fetchedAt = DateTime.now().millisecondsSinceEpoch;
    final items = teams
        .map((team) => standardSerializers.serializeWith(Team.serializer, team))
        .toList(growable: false);
    return history.putAll({
      _key: {'fetchedAt': fetchedAt, 'items': items},
      _headKey: {
        'fetchedAt': fetchedAt,
        'items': items.take(firstPageSize).toList(growable: false),
      },
    }, isCurrent: isCurrent);
  }
}
