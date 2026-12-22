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

  bool isFresh(int fetchedAt, {required DateTime now}) =>
      cacheStrategy.isFresh(fetchedAt, now: now);

  Future<({List<Team> teams, int fetchedAt})?> read() async {
    final value = await history.readRebuildable(_key);
    if (value is! Map ||
        value['fetchedAt'] is! int ||
        value['items'] is! List) {
      return null;
    }
    try {
      final teams = (value['items'] as List)
          .map((item) =>
              standardSerializers.deserializeWith(Team.serializer, item)!)
          .toList(growable: false);
      return (teams: teams, fetchedAt: value['fetchedAt'] as int);
    } catch (_) {
      return null;
    }
  }

  Future<void> write(List<Team> teams, {required bool Function() isCurrent}) =>
      history.putAll({
        _key: {
          'fetchedAt': DateTime.now().millisecondsSinceEpoch,
          'items': teams
              .map((team) =>
                  standardSerializers.serializeWith(Team.serializer, team))
              .toList(growable: false),
        },
      }, isCurrent: isCurrent);
}
