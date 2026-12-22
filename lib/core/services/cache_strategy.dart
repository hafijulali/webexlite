import 'package:hive_ce/hive.dart';

import '../constants/constants.dart';

enum CacheStrategy {
  short,
  mid,
  long;

  static const _defaultShortMinutes = 15;

  static int shortMinutes(Box<dynamic>? settings) {
    final value = settings?.isOpen == true
        ? settings!.get(Constants().cacheExpiryTimeSettingsKey)
        : null;
    return value is int && value > 0 ? value : _defaultShortMinutes;
  }

  Duration? maxAge({Box<dynamic>? settings}) => switch (this) {
        short => Duration(minutes: shortMinutes(settings)),
        mid => const Duration(hours: 24),
        long => null,
      };

  /// The caller validates the record before checking its freshness. Expired
  /// snapshots remain available as fallback until a refresh can replace them.
  bool isFresh(Object? fetchedAt,
      {required DateTime now, Box<dynamic>? settings}) {
    final lifetime = maxAge(settings: settings);
    if (lifetime == null) return true;
    if (fetchedAt is! int) return false;
    final age = now.millisecondsSinceEpoch - fetchedAt;
    return age >= 0 && age < lifetime.inMilliseconds;
  }
}
