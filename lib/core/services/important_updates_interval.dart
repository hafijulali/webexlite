import 'package:hive_ce/hive.dart';
import 'package:intl/intl.dart';

const importantUpdatesIntervalKey = 'important_updates_interval_seconds';
const importantUpdatesIntervals = <int, String>{
  30: '30 seconds',
  60: '1 minute',
  300: '5 minutes',
  900: '15 minutes',
  1800: '30 minutes',
  3600: '1 hour',
  7200: '2 hours',
  14400: '4 hours',
  28800: '8 hours',
};

int importantUpdatesSeconds(Object? value) =>
    value is int && importantUpdatesIntervals.containsKey(value) ? value : 300;

List<String> importantUpdateRoomIds(Box? favorites, Box? blocks) {
  if (favorites?.isOpen != true || blocks?.isOpen != true) return const [];
  return [
    for (final id in favorites!.keys.whereType<String>())
      if (id.isNotEmpty && !blocks!.containsKey(id)) id,
  ];
}

DateTime webexRetryDeadline(String? retryAfter, DateTime now) {
  final seconds = int.tryParse(retryAfter?.trim() ?? '');
  if (seconds != null && seconds >= 0) {
    // Bound only at DateTime's representable limit.
    final limit = (8640000000000000 - now.millisecondsSinceEpoch) ~/ 1000;
    return now.add(Duration(seconds: seconds.clamp(0, limit)));
  }
  if (retryAfter != null) {
    try {
      return DateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", 'en_US')
          .parseStrict(retryAfter, true);
    } on FormatException {
      // The server did not supply a usable deadline.
    }
  }
  return now.add(const Duration(minutes: 15));
}
