import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/polling_strategy.dart';

void main() {
  test('defaults are half open and cross midnight', () {
    final policy = PollingStrategy(PollingStrategy.defaultRanges,
        toLocal: (instant) => instant);
    for (final (hour, minute, expected) in [
      (0, 0, 60),
      (8, 59, 60),
      (9, 0, 15),
      (11, 59, 15),
      (12, 0, 30),
      (17, 59, 30),
      (18, 0, 15),
      (20, 59, 15),
      (21, 0, 60),
      (23, 59, 60),
    ]) {
      expect(
          policy.intervalAt(DateTime.utc(2026, 1, 1, hour, minute)).inMinutes,
          expected);
    }
  });

  test('validates full coverage, overlaps, boundaries and minute intervals',
      () {
    final policy = PollingStrategy({'21:45-09:20': 50, '09:20-21:45': 20},
        toLocal: (instant) => instant);
    expect(policy.intervalAt(DateTime.utc(2026, 1, 1, 9, 19)).inMinutes, 50);
    expect(policy.intervalAt(DateTime.utc(2026, 1, 1, 9, 20)).inMinutes, 20);
    expect(PollingStrategy({'00:00-24:00': 15}), isA<PollingStrategy>());
    for (final ranges in <Map<String, int>>[
      {},
      {'0-23': 15},
      {'0-13': 15, '12-24': 30},
      {'0-24': 0},
      {'0-24': 1441},
      {'24-0': 15},
      {'0-12:60': 15},
      {'0-0': 15},
      {'malformed': 15},
    ]) {
      expect(() => PollingStrategy(ranges), throwsFormatException);
    }
  });

  test('cadence coalesces missed periods and resumes a bounded continuation',
      () {
    var now = DateTime.utc(2026, 1, 1, 12, 30);
    final policy = PollingStrategy(PollingStrategy.defaultRanges,
        clock: () => now, toLocal: (instant) => instant);
    final previous = now.subtract(const Duration(days: 3));
    expect(policy.isDue(lastCompleted: previous), isTrue);
    final completed = now;
    expect(policy.isDue(lastCompleted: completed), isFalse);
    expect(
        policy.isDue(lastCompleted: completed, hasContinuation: true), isTrue);
    now = completed.add(const Duration(minutes: 29));
    expect(policy.isDue(lastCompleted: completed), isFalse);
    now = completed.add(const Duration(minutes: 30));
    expect(policy.isDue(lastCompleted: completed), isTrue);
    now = completed.subtract(const Duration(minutes: 1));
    expect(
        policy.isDue(lastCompleted: completed, hasContinuation: true), isFalse);
  });

  test('spring DST skips wall time without skipping elapsed time', () {
    final transition = DateTime.utc(2026, 3, 8, 7);
    var now = transition;
    final policy = PollingStrategy({'0-3': 60, '3-24': 15},
        clock: () => now,
        toLocal: (instant) => instant
            .subtract(Duration(hours: instant.isBefore(transition) ? 5 : 4)));
    final completed = transition.subtract(const Duration(minutes: 5));
    expect(policy.intervalAt(now).inMinutes, 15);
    expect(policy.isDue(lastCompleted: completed), isFalse);
    now = now.add(const Duration(minutes: 10));
    expect(policy.isDue(lastCompleted: completed), isTrue);
  });

  test('fall DST uses elapsed time despite a repeated local hour', () {
    final transition = DateTime.utc(2026, 11, 1, 6);
    var now = transition.add(const Duration(minutes: 15));
    final policy = PollingStrategy({'0-24': 15},
        clock: () => now,
        toLocal: (instant) => instant
            .subtract(Duration(hours: instant.isBefore(transition) ? 4 : 5)));
    final completed = transition.subtract(const Duration(minutes: 45));
    expect(policy.isDue(lastCompleted: completed), isTrue);
    now = now.add(const Duration(minutes: 1));
    expect(
        policy.isDue(lastCompleted: now.subtract(const Duration(minutes: 1))),
        isFalse);
  });

  test('zone changes apply the new local band without inventing elapsed time',
      () {
    final now = DateTime.utc(2026, 1, 1, 8);
    var offset = Duration.zero;
    final policy = PollingStrategy(PollingStrategy.defaultRanges,
        clock: () => now, toLocal: (instant) => instant.add(offset));
    final completed = now.subtract(const Duration(minutes: 20));
    expect(policy.isDue(lastCompleted: completed), isFalse);
    offset = const Duration(hours: 2);
    expect(policy.isDue(lastCompleted: completed), isTrue);
  });
}
