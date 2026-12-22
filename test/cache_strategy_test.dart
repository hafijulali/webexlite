import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/cache_strategy.dart';

class _Settings extends Fake implements Box<dynamic> {
  Object? minutes;

  @override
  bool get isOpen => true;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      key == Constants().cacheExpiryTimeSettingsKey ? minutes : defaultValue;
}

void main() {
  final now = DateTime.utc(2026, 12, 22);
  int fetched(Duration age) => now.subtract(age).millisecondsSinceEpoch;

  test('short is fresh for 15 minutes by default and follows saved settings',
      () {
    final settings = _Settings();
    bool fresh(Duration age) =>
        CacheStrategy.short.isFresh(fetched(age), now: now, settings: settings);
    expect(fresh(const Duration(minutes: 14, seconds: 59)), isTrue);
    expect(fresh(const Duration(minutes: 15)), isFalse);
    settings.minutes = 30;
    expect(fresh(const Duration(minutes: 15)), isTrue);
    expect(fresh(const Duration(minutes: 30)), isFalse);
    settings.minutes = -1;
    expect(fresh(const Duration(minutes: 15)), isFalse);
  });

  test('mid expires at 24 hours independently of the short setting', () {
    final settings = _Settings()..minutes = 5;
    bool fresh(Object? at) =>
        CacheStrategy.mid.isFresh(at, now: now, settings: settings);
    expect(fresh(fetched(const Duration(hours: 23, minutes: 59))), isTrue);
    expect(fresh(fetched(const Duration(hours: 24))), isFalse);
    expect(fresh(null), isFalse);
    expect(fresh(now.millisecondsSinceEpoch + 1), isFalse);
  });

  test('long keeps validated old and legacy untimestamped records fresh', () {
    expect(CacheStrategy.long.maxAge(), isNull);
    expect(CacheStrategy.long.isFresh(0, now: now), isTrue);
    expect(CacheStrategy.long.isFresh(null, now: now), isTrue);
  });
}
