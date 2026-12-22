/// Decides whether one OS execution opportunity can start a new scan.
/// Wall-clock bands are device-local; elapsed intervals use absolute time.
class PollingStrategy {
  factory PollingStrategy(
    Map<String, int> ranges, {
    DateTime Function()? clock,
    DateTime Function(DateTime)? toLocal,
  }) {
    final intervals = List<int>.filled(1440, 0);
    for (final entry in ranges.entries) {
      final ends = entry.key.split('-');
      if (ends.length != 2) {
        throw FormatException('Invalid polling range', entry.key);
      }
      final start = _minute(ends.first);
      final end = _minute(ends.last, end: true);
      final interval = entry.value;
      if (interval < 1 || interval > 1440 || start == end) {
        throw FormatException('Invalid polling interval or range', entry.key);
      }
      final stop = end < start ? end + 1440 : end;
      for (var offset = start; offset < stop; offset++) {
        final minute = offset % 1440;
        if (intervals[minute] != 0) {
          throw FormatException('Overlapping polling range', entry.key);
        }
        intervals[minute] = interval;
      }
    }
    if (intervals.contains(0)) {
      throw const FormatException('Polling ranges must cover the full day');
    }
    return PollingStrategy._(
      intervals,
      clock ?? DateTime.now,
      toLocal ?? (instant) => instant.toLocal(),
    );
  }

  PollingStrategy._(this._intervals, this._clock, this._toLocal);

  static const defaultRanges = {
    '21-9': 60,
    '9-12': 15,
    '12-18': 30,
    '18-21': 15,
  };

  final List<int> _intervals;
  final DateTime Function() _clock;
  final DateTime Function(DateTime) _toLocal;

  static final _time = RegExp(r'^([0-9]{1,2})(?::([0-9]{2}))?$');

  static int _minute(String value, {bool end = false}) {
    final match = _time.firstMatch(value.trim());
    if (match == null) throw FormatException('Invalid polling time', value);
    final hour = int.parse(match.group(1)!);
    final minute = int.parse(match.group(2) ?? '0');
    if (end && hour == 24 && minute == 0) return 1440;
    if (hour > 23 || minute > 59) {
      throw FormatException('Polling time out of range', value);
    }
    return hour * 60 + minute;
  }

  Duration intervalAt(DateTime instant) {
    final local = _toLocal(instant);
    return Duration(minutes: _intervals[local.hour * 60 + local.minute]);
  }

  /// An unfinished window resumes on the next permitted opportunity. Missed
  /// intervals coalesce into one scan; the scanner bounds its work per run.
  bool isDue({DateTime? lastCompleted, bool hasContinuation = false}) {
    final instant = _clock();
    if (lastCompleted != null && instant.isBefore(lastCompleted)) return false;
    return hasContinuation ||
        lastCompleted == null ||
        instant.difference(lastCompleted) >= intervalAt(instant);
  }
}
